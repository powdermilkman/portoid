package com.genymobile.scrcpy.video;

import com.genymobile.scrcpy.AndroidVersions;
import com.genymobile.scrcpy.FakeContext;
import com.genymobile.scrcpy.Options;
import com.genymobile.scrcpy.model.ConfigurationException;
import com.genymobile.scrcpy.model.Orientation;
import com.genymobile.scrcpy.model.Size;
import com.genymobile.scrcpy.opengl.AffineOpenGLFilter;
import com.genymobile.scrcpy.opengl.OpenGLFilter;
import com.genymobile.scrcpy.opengl.OpenGLRunner;
import com.genymobile.scrcpy.util.AffineMatrix;
import com.genymobile.scrcpy.util.HandlerExecutor;
import com.genymobile.scrcpy.util.Ln;
import com.genymobile.scrcpy.util.LogUtils;
import com.genymobile.scrcpy.wrappers.ServiceManager;

import android.annotation.SuppressLint;
import android.annotation.TargetApi;
import android.content.Context;
import android.graphics.Rect;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraConstrainedHighSpeedCaptureSession;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureFailure;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.OutputConfiguration;
import android.hardware.camera2.params.SessionConfiguration;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.MediaCodec;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Range;
import android.view.Surface;

import java.io.IOException;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Optional;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Executor;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.stream.Stream;

public class CameraCapture extends SurfaceCapture {

    public static final float[] VFLIP_MATRIX = {
            1, 0, 0, 0, // column 1
            0, -1, 0, 0, // column 2
            0, 0, 1, 0, // column 3
            0, 1, 0, 1, // column 4
    };

    private static final float ZOOM_FACTOR = 1 + 1 / 16f;

    private final String explicitCameraId;
    private final CameraFacing cameraFacing;
    private final Size explicitSize;
    private final CameraAspectRatio aspectRatio;
    private final int fps;
    private final boolean highSpeed;
    private final Rect crop;
    private final Orientation captureOrientation;
    private final float angle;
    private final boolean initialTorch;
    private float zoom;

    private VideoConstraints videoConstraints;

    private String cameraId;
    private Size captureSize;
    private Size videoSize; // after OpenGL transforms
    private Range<Float> zoomRange;

    private AffineMatrix transform;
    private OpenGLRunner glRunner;

    private HandlerThread cameraThread;
    private Handler cameraHandler;
    private CameraDevice cameraDevice;
    private Executor cameraExecutor;

    private final AtomicBoolean disconnected = new AtomicBoolean();

    // The following fields must be accessed only from the camera thread
    private boolean started;
    private CaptureRequest.Builder requestBuilder;
    private CameraCaptureSession currentSession;

    public CameraCapture(Options options) {
        this.explicitCameraId = options.getCameraId();
        this.cameraFacing = options.getCameraFacing();
        this.explicitSize = options.getCameraSize();
        this.aspectRatio = options.getCameraAspectRatio();
        this.fps = options.getCameraFps();
        this.highSpeed = options.getCameraHighSpeed();
        this.crop = options.getCrop();
        this.captureOrientation = options.getCaptureOrientation();
        assert captureOrientation != null;
        String mode = options.getCameraFollow();
        this.test = mode.endsWith("-test"); // testing: fake turns instead of the sensor
        this.level = mode.startsWith("level");
        this.follow = level || mode.startsWith("turn");
        this.angle = options.getAngle();
        this.initialTorch = options.getCameraTorch();
        this.zoom = options.getCameraZoom();
    }

    @Override
    protected void init(VideoConstraints videoConstraints) throws ConfigurationException, IOException {
        this.videoConstraints = videoConstraints;

        cameraThread = new HandlerThread("camera");
        cameraThread.start();

        Handler handler = new Handler(cameraThread.getLooper());
        setCameraHandler(handler); // synchronized
        cameraExecutor = new HandlerExecutor(handler);

        boolean initialized = false;
        try {
            cameraId = selectCamera(explicitCameraId, cameraFacing);
            if (cameraId == null) {
                throw new ConfigurationException("No matching camera found");
            }

            Ln.i("Using camera '" + cameraId + "'");
            cameraDevice = openCamera(cameraId);
            CameraCharacteristics chars = ServiceManager.getCameraManager().getCameraCharacteristics(cameraId);
            Integer lens = chars.get(CameraCharacteristics.LENS_FACING);
            frontLens = lens != null && lens == CameraCharacteristics.LENS_FACING_FRONT;
            Integer mount = chars.get(CameraCharacteristics.SENSOR_ORIENTATION);
            sensorQuarters = mount != null ? (mount / 90) % 4 : 0;
            if (follow) {
                startFollowing(handler);
            }
            initialized = true;
        } catch (CameraAccessException | InterruptedException e) {
            throw new IOException(e);
        } finally {
            if (!initialized) {
                // release() is not called if init fails
                cameraThread.quitSafely();
            }
        }
    }

    @Override
    public void prepare() throws IOException {
        try {
            int maxSize = videoConstraints.getMaxSize();
            captureSize = selectSize(cameraId, explicitSize, maxSize, aspectRatio, highSpeed);
            if (captureSize == null) {
                throw new IOException("Could not select camera size");
            }
        } catch (CameraAccessException e) {
            throw new IOException(e);
        }

        VideoFilter filter = new VideoFilter(captureSize);

        if (crop != null) {
            filter.addCrop(crop, false);
        }

        if (level && !captureOrientation.isFlipped()) {
            levelOutput = levelOutputSize();
            if (!levelStarted) {
                levelAngle = -captureOrientation.getRotation() * 90;
                levelStarted = true;
            }
            transform = levelTransform(levelAngle);
            videoSize = levelOutput.align(videoConstraints.getAlignment());
            return;
        }

        Orientation orientation = captureOrientation;
        if (follow && !captureOrientation.isFlipped()) {
            // The phone turned by deviceRotation quarter turns (counter-clockwise, like a display
            // rotation); turn the picture back so the world stays upright. A front lens faces
            // the other way, so its picture turns the other way.
            // Upright = the sensor's mounting turn, plus the user's extra turn (captureOrientation).
            int r = deviceRotation;
            int cw = (sensorQuarters + captureOrientation.getRotation() + (frontLens ? r : 4 - r)) % 4;
            orientation = Orientation.values()[cw];
        }
        if (orientation != Orientation.Orient0) {
            filter.addOrientation(orientation);
        }

        filter.addAngle(angle);

        transform = filter.getInverseTransform();
        videoSize = filter.getOutputSize().align(videoConstraints.getAlignment());

        if (!videoSize.equals(captureSize) && transform == null) {
            // The camera stream can only be rendered on a surface matching the input size.
            // If the video constraints change the size, an intermediate OpenGL filter is required.
            transform = AffineMatrix.IDENTITY;
        }
    }

    private static String selectCamera(String explicitCameraId, CameraFacing cameraFacing) throws CameraAccessException, ConfigurationException {
        CameraManager cameraManager = ServiceManager.getCameraManager();

        String[] cameraIds = cameraManager.getCameraIdList();
        if (explicitCameraId != null) {
            if (!Arrays.asList(cameraIds).contains(explicitCameraId)) {
                Ln.e("Camera with id " + explicitCameraId + " not found\n" + LogUtils.buildCameraListMessage(false));
                throw new ConfigurationException("Camera id not found");
            }
            return explicitCameraId;
        }

        if (cameraFacing == null) {
            // Use the first one
            return cameraIds.length > 0 ? cameraIds[0] : null;
        }

        for (String cameraId : cameraIds) {
            CameraCharacteristics characteristics = cameraManager.getCameraCharacteristics(cameraId);

            int facing = characteristics.get(CameraCharacteristics.LENS_FACING);
            if (cameraFacing.value() == facing) {
                return cameraId;
            }
        }

        // Not found
        return null;
    }

    @TargetApi(AndroidVersions.API_24_ANDROID_7_0)
    private static Size selectSize(String cameraId, Size explicitSize, int maxSize, CameraAspectRatio aspectRatio, boolean highSpeed)
            throws CameraAccessException {
        if (explicitSize != null) {
            return explicitSize;
        }

        CameraManager cameraManager = ServiceManager.getCameraManager();
        CameraCharacteristics characteristics = cameraManager.getCameraCharacteristics(cameraId);

        StreamConfigurationMap configs = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
        android.util.Size[] sizes = highSpeed ? configs.getHighSpeedVideoSizes() : configs.getOutputSizes(MediaCodec.class);
        if (sizes == null) {
            return null;
        }

        Stream<android.util.Size> stream = Arrays.stream(sizes);
        if (maxSize > 0) {
            stream = stream.filter(it -> it.getWidth() <= maxSize && it.getHeight() <= maxSize);
        }

        Float targetAspectRatio = resolveAspectRatio(aspectRatio, characteristics);
        if (targetAspectRatio != null) {
            stream = stream.filter(it -> {
                float ar = ((float) it.getWidth() / it.getHeight());
                float arRatio = ar / targetAspectRatio;
                // Accept if the aspect ratio is the target aspect ratio + or - 10%
                return arRatio >= 0.9f && arRatio <= 1.1f;
            });
        }

        Optional<android.util.Size> selected = stream.max((s1, s2) -> {
            // Greater width is better
            int cmp = Integer.compare(s1.getWidth(), s2.getWidth());
            if (cmp != 0) {
                return cmp;
            }

            if (targetAspectRatio != null) {
                // Closer to the target aspect ratio is better
                float ar1 = ((float) s1.getWidth() / s1.getHeight());
                float arRatio1 = ar1 / targetAspectRatio;
                float distance1 = Math.abs(1 - arRatio1);

                float ar2 = ((float) s2.getWidth() / s2.getHeight());
                float arRatio2 = ar2 / targetAspectRatio;
                float distance2 = Math.abs(1 - arRatio2);

                // Reverse the order because lower distance is better
                cmp = Float.compare(distance2, distance1);
                if (cmp != 0) {
                    return cmp;
                }
            }

            // Greater height is better
            return Integer.compare(s1.getHeight(), s2.getHeight());
        });

        if (selected.isPresent()) {
            android.util.Size size = selected.get();
            return new Size(size.getWidth(), size.getHeight());
        }

        // Not found
        return null;
    }

    private static Float resolveAspectRatio(CameraAspectRatio ratio, CameraCharacteristics characteristics) {
        if (ratio == null) {
            return null;
        }

        if (ratio.isSensor()) {
            Rect activeSize = characteristics.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE);
            return (float) activeSize.width() / activeSize.height();
        }

        return ratio.getAspectRatio();
    }

    @TargetApi(AndroidVersions.API_30_ANDROID_11)
    @Override
    public void start(Surface surface) throws IOException {
        if (transform != null) {
            assert glRunner == null;
            AffineOpenGLFilter glFilter = new AffineOpenGLFilter(transform);
            levelFilter = level ? glFilter : null;
            // The transform matrix returned by SurfaceTexture is incorrect for camera capture (it often contains an additional unexpected 90°
            // rotation). Use a vertical flip transform matrix instead.
            glRunner = new OpenGLRunner(glFilter, VFLIP_MATRIX);
            surface = glRunner.start(captureSize, videoSize, surface);
        }

        cameraHandler.post(() -> {
            assertCameraThread();
            started = true;
        });

        Surface captureSurface = surface;
        OutputConfiguration outputConfig = new OutputConfiguration(captureSurface);
        List<OutputConfiguration> outputs = Collections.singletonList(outputConfig);
        int sessionType = highSpeed ? SessionConfiguration.SESSION_HIGH_SPEED : SessionConfiguration.SESSION_REGULAR;
        SessionConfiguration sessionConfig = new SessionConfiguration(sessionType, outputs, cameraExecutor, new CameraCaptureSession.StateCallback() {
            @Override
            public void onConfigured(CameraCaptureSession session) {
                assertCameraThread();
                if (!started) {
                    // Stopped on the encoder thread between the call to start() and this callback
                    return;
                }

                CameraManager cameraManager = ServiceManager.getCameraManager();
                try {
                    CameraCharacteristics characteristics = cameraManager.getCameraCharacteristics(cameraId);
                    zoomRange = characteristics.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE);
                } catch (CameraAccessException e) {
                    Ln.w("Could not get camera characteristics");
                }

                try {
                    requestBuilder = cameraDevice.createCaptureRequest(CameraDevice.TEMPLATE_RECORD);
                    requestBuilder.addTarget(captureSurface);

                    if (fps > 0) {
                        requestBuilder.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, new Range<>(fps, fps));
                    }
                    if (initialTorch) {
                        Ln.i("Turn camera torch on");
                        requestBuilder.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_TORCH);
                    }
                    if (zoom != 1) {
                        zoom = clampZoom(zoom);
                        Ln.i("Set camera zoom: " + zoom);
                        requestBuilder.set(CaptureRequest.CONTROL_ZOOM_RATIO, zoom);
                    }

                    CaptureRequest request = requestBuilder.build();
                    setRepeatingRequest(session, request);
                    currentSession = session;
                } catch (CameraAccessException e) {
                    Ln.e("Camera error", e);
                    disconnected.set(true);
                    getCaptureControl().reset(CaptureControl.RESET_REASON_TERMINATED);
                }
            }

            @Override
            public void onConfigureFailed(CameraCaptureSession session) {
                Ln.e("Camera configuration error");
                disconnected.set(true);
                getCaptureControl().reset(CaptureControl.RESET_REASON_TERMINATED);
            }
        });

        try {
            cameraDevice.createCaptureSession(sessionConfig);
        } catch (CameraAccessException e) {
            stop();
            throw new IOException(e);
        }
    }

    @Override
    public void stop() {
        cameraHandler.post(() -> {
            assertCameraThread();
            if (currentSession != null) {
                try {
                    currentSession.stopRepeating();
                } catch (CameraAccessException | IllegalStateException e) {
                    // The session may already be closed (for example if the camera has been disconnected)
                    Ln.d("Could not stop repeating capture request: " + e.getMessage());
                }
            }
            currentSession = null;
            requestBuilder = null;
            started = false;
        });

        if (glRunner != null) {
            glRunner.stopAndRelease();
            glRunner = null;
        }
    }

    // Portoid: following the phone's rotation.
    private final boolean follow;
    private final boolean level;
    private final boolean test;
    private boolean frontLens;
    private int sensorQuarters;       // how the camera sensor is mounted, clockwise quarter turns
    private volatile AffineOpenGLFilter levelFilter;
    private Size levelOutput;
    private volatile double levelAngle;     // clockwise degrees the picture is turned
    private boolean levelStarted;
    private double gx;
    private double gy = 9.8;                 // smoothed gravity across the screen
    private volatile int deviceRotation; // quarter turns, counter-clockwise, 0..3
    private SensorManager sensorManager;
    private SensorEventListener sensorListener;

    private void startFollowing(Handler handler) {
        if (test) {
            final int[] step = {0};
            Runnable tick = new Runnable() {
                @Override
                public void run() {
                    step[0]++;
                    if (level) {
                        double a = (step[0] * 7) % 360;
                        float x = (float) (-9.8 * Math.sin(Math.toRadians(a)));
                        float y = (float) (9.8 * Math.cos(Math.toRadians(a)));
                        for (int i = 0; i < 30; i++) {
                            onGravity(new float[] {x, y, 0});
                        }
                        handler.postDelayed(this, 100);
                    } else {
                        deviceRotation = step[0] % 4;
                        Ln.i("camera follow test: phone turned to " + (deviceRotation * 90));
                        getCaptureControl().reset(CaptureControl.RESET_REASON_DISPLAY_PROPERTIES_CHANGED);
                        handler.postDelayed(this, 4000);
                    }
                }
            };
            handler.postDelayed(tick, 3000);
            return;
        }
        try {
            sensorManager = (SensorManager) FakeContext.get().getSystemService(Context.SENSOR_SERVICE);
            if (sensorManager == null) {
                Ln.w("camera follow: no sensor service");
                return;
            }
            // The sensor the system's own auto-rotate uses (values[0] = 0..3), else gravity.
            Sensor turn = level ? null : sensorManager.getDefaultSensor(27 /* Sensor.TYPE_DEVICE_ORIENTATION */);
            final boolean direct = turn != null;
            // Gravity (accelerometer with hand movement filtered out by the phone), else raw.
            Sensor sensor = direct ? turn : sensorManager.getDefaultSensor(Sensor.TYPE_GRAVITY);
            if (sensor == null) {
                sensor = sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER);
            }
            if (sensor == null) {
                Ln.w("camera follow: no orientation sensor");
                return;
            }
            sensorListener = new SensorEventListener() {
                @Override
                public void onSensorChanged(SensorEvent event) {
                    if (level) {
                        onGravity(event.values);
                        return;
                    }
                    int r = direct ? Math.round(event.values[0]) : fromGravity(event.values);
                    if (r < 0 || r > 3 || r == deviceRotation) {
                        return;
                    }
                    Ln.i("camera follow: phone turned to " + (r * 90));
                    deviceRotation = r;
                    getCaptureControl().reset(CaptureControl.RESET_REASON_DISPLAY_PROPERTIES_CHANGED);
                }

                @Override
                public void onAccuracyChanged(Sensor sensor, int accuracy) {
                    // ignored
                }
            };
            sensorManager.registerListener(sensorListener, sensor,
                    level ? SensorManager.SENSOR_DELAY_GAME : SensorManager.SENSOR_DELAY_NORMAL, handler);
            Ln.i("camera follow: using " + sensor.getName());
        } catch (RuntimeException e) {
            Ln.w("camera follow: unavailable", e);
        }
    }

    /** How far the phone is turned clockwise from upright, in degrees, or NaN lying flat. */
    private static double clockwiseTilt(double x, double y) {
        if (x * x + y * y < 9) {
            return Double.NaN;
        }
        double cw = 90 - Math.toDegrees(Math.atan2(y, -x)); // as OrientationEventListener
        return (cw % 360 + 360) % 360;
    }

    /** Quarter turns (counter-clockwise) from gravity, only when clearly tilted past the diagonal. */
    private int fromGravity(float[] g) {
        double cw = clockwiseTilt(g[0], g[1]);
        if (Double.isNaN(cw)) {
            return deviceRotation; // lying flat: keep what we had
        }
        double ccw = (360 - cw) % 360;
        for (int q = 0; q < 4; q++) {
            double d = Math.abs(((ccw - q * 90 + 540) % 360) - 180);
            if (d < 30) {
                return q;
            }
        }
        return deviceRotation;
    }

    /** Horizon lock: turn the picture by exactly the phone's tilt, smoothed. */
    private void onGravity(float[] g) {
        gx += 0.08 * (g[0] - gx);
        gy += 0.08 * (g[1] - gy);
        double cw = clockwiseTilt(gx, gy);
        if (Double.isNaN(cw)) {
            return; // flat on a table: the horizon is undefined, keep the last framing
        }
        // The content turns by the sensor mounting plus the phone's tilt (the other way for a
        // front lens); the frame already includes the mounting and the user's extra turn.
        double angle = (frontLens ? -cw : cw) - captureOrientation.getRotation() * 90;
        double change = Math.abs(((angle - levelAngle + 540) % 360) - 180);
        if (change < 0.15) {
            return;
        }
        levelAngle = angle;
        AffineOpenGLFilter f = levelFilter;
        if (f != null && levelOutput != null) {
            f.setTransform(levelTransform(angle));
        }
    }

    /** The output frame for horizon lock: the camera frame after the chosen (calibrated) turn. */
    private Orientation levelFrame() {
        return Orientation.values()[(sensorQuarters + captureOrientation.getRotation()) % 4];
    }

    private Size levelOutputSize() {
        VideoFilter f = new VideoFilter(captureSize);
        if (levelFrame() != Orientation.Orient0) {
            f.addOrientation(levelFrame());
        }
        return f.getOutputSize();
    }

    /** The calibrated turn, then the picture turned by angle and zoomed in just enough that
        no corner of the turned picture shows, at the same output size. */
    private AffineMatrix levelTransform(double angle) {
        VideoFilter f = new VideoFilter(captureSize);
        if (levelFrame() != Orientation.Orient0) {
            f.addOrientation(levelFrame());
        }
        Size out = f.getOutputSize();
        f.addAngle(angle);
        double w = out.getWidth();
        double h = out.getHeight();
        double c = Math.abs(Math.cos(Math.toRadians(angle)));
        double sn = Math.abs(Math.sin(Math.toRadians(angle)));
        double zoom = Math.max((w * c + h * sn) / w, (w * sn + h * c) / h);
        int cw = (int) Math.floor(w / zoom);
        int ch = (int) Math.floor(h / zoom);
        int left = (int) Math.round((w - cw) / 2);
        int top = (int) Math.round((h - ch) / 2);
        f.addCrop(new Rect(left, top, left + cw, top + ch), false);
        f.addResize(out);
        AffineMatrix m = f.getInverseTransform();
        return m != null ? m : AffineMatrix.IDENTITY;
    }

    private void stopFollowing() {
        if (sensorManager != null && sensorListener != null) {
            sensorManager.unregisterListener(sensorListener);
        }
        sensorListener = null;
    }

    @Override
    public void release() {
        stopFollowing();
        if (cameraDevice != null) {
            cameraDevice.close();
        }
        if (cameraThread != null) {
            cameraThread.quitSafely();
        }
    }

    @Override
    public Size getSize() {
        return videoSize;
    }

    @Override
    protected boolean applyNewVideoConstraints(VideoConstraints videoConstraints) {
        if (explicitSize != null) {
            return false;
        }

        this.videoConstraints = videoConstraints;
        return true;
    }

    @SuppressLint("MissingPermission")
    @TargetApi(AndroidVersions.API_31_ANDROID_12)
    private CameraDevice openCamera(String id) throws CameraAccessException, InterruptedException {
        CompletableFuture<CameraDevice> future = new CompletableFuture<>();
        ServiceManager.getCameraManager().openCamera(id, new CameraDevice.StateCallback() {
            @Override
            public void onOpened(CameraDevice camera) {
                Ln.d("Camera opened successfully");
                future.complete(camera);
            }

            @Override
            public void onDisconnected(CameraDevice camera) {
                Ln.w("Camera disconnected");
                disconnected.set(true);
                getCaptureControl().reset(CaptureControl.RESET_REASON_TERMINATED);
                if (future.completeExceptionally(new CameraAccessException(CameraAccessException.CAMERA_DISCONNECTED))) {
                    // The camera device was not returned to the caller, close it here
                    camera.close();
                }
            }

            @Override
            public void onError(CameraDevice camera, int error) {
                int cameraAccessExceptionErrorCode;
                switch (error) {
                    case CameraDevice.StateCallback.ERROR_CAMERA_IN_USE:
                        cameraAccessExceptionErrorCode = CameraAccessException.CAMERA_IN_USE;
                        break;
                    case CameraDevice.StateCallback.ERROR_MAX_CAMERAS_IN_USE:
                        cameraAccessExceptionErrorCode = CameraAccessException.MAX_CAMERAS_IN_USE;
                        break;
                    case CameraDevice.StateCallback.ERROR_CAMERA_DISABLED:
                        cameraAccessExceptionErrorCode = CameraAccessException.CAMERA_DISABLED;
                        break;
                    case CameraDevice.StateCallback.ERROR_CAMERA_DEVICE:
                    case CameraDevice.StateCallback.ERROR_CAMERA_SERVICE:
                    default:
                        cameraAccessExceptionErrorCode = CameraAccessException.CAMERA_ERROR;
                        break;
                }

                Ln.e("Camera error: " + error);
                disconnected.set(true);
                getCaptureControl().reset(CaptureControl.RESET_REASON_TERMINATED);
                if (future.completeExceptionally(new CameraAccessException(cameraAccessExceptionErrorCode))) {
                    // The camera device was not returned to the caller, close it here
                    camera.close();
                }
            }
        }, cameraHandler);

        try {
            return future.get();
        } catch (ExecutionException e) {
            throw (CameraAccessException) e.getCause();
        }
    }

    @TargetApi(AndroidVersions.API_31_ANDROID_12)
    private void setRepeatingRequest(CameraCaptureSession session, CaptureRequest request) throws CameraAccessException {
        CameraCaptureSession.CaptureCallback callback = new CameraCaptureSession.CaptureCallback() {
            @Override
            public void onCaptureStarted(CameraCaptureSession session, CaptureRequest request, long timestamp, long frameNumber) {
                // Called for each frame captured, do nothing
            }

            @Override
            public void onCaptureFailed(CameraCaptureSession session, CaptureRequest request, CaptureFailure failure) {
                Ln.w("Camera capture failed: frame " + failure.getFrameNumber());
            }
        };

        if (highSpeed) {
            CameraConstrainedHighSpeedCaptureSession highSpeedSession = (CameraConstrainedHighSpeedCaptureSession) session;
            List<CaptureRequest> requests = highSpeedSession.createHighSpeedRequestList(request);
            highSpeedSession.setRepeatingBurst(requests, callback, cameraHandler);
        } else {
            session.setRepeatingRequest(request, callback, cameraHandler);
        }
    }

    @Override
    public boolean isClosed() {
        return disconnected.get();
    }

    private synchronized void setCameraHandler(Handler cameraHandler) {
        this.cameraHandler = cameraHandler;
    }

    private synchronized Handler getCameraHandler() {
        return cameraHandler;
    }

    public void setTorchEnabled(boolean enabled) {
        Handler handler = getCameraHandler(); // synchronized
        if (handler == null) {
            Ln.w("Camera torch request before initialization ignored");
            return;
        }
        handler.post(() -> {
            assertCameraThread();
            if (currentSession != null && requestBuilder != null) {
                try {
                    Ln.i("Turn camera torch " + (enabled ? "on" : "off"));
                    requestBuilder.set(CaptureRequest.FLASH_MODE, enabled ? CaptureRequest.FLASH_MODE_TORCH : CaptureRequest.FLASH_MODE_OFF);
                    CaptureRequest request = requestBuilder.build();
                    setRepeatingRequest(currentSession, request);
                } catch (CameraAccessException e) {
                    Ln.e("Camera error", e);
                }
            }
        });
    }

    @TargetApi(AndroidVersions.API_30_ANDROID_11)
    private void zoom(boolean in) {
        Handler handler = getCameraHandler(); // synchronized
        if (handler == null) {
            Ln.w("Camera zoom request before initialization ignored");
            return;
        }
        handler.post(() -> {
            assertCameraThread();
            if (currentSession != null && requestBuilder != null) {
                // Always align to log values
                double z = Math.round(Math.log(zoom) / Math.log(ZOOM_FACTOR));
                double dir = in ? 1 : -1;
                zoom = (float) Math.pow(ZOOM_FACTOR, z + dir);

                try {
                    zoom = clampZoom(zoom);
                    Ln.i("Set camera zoom: " + zoom);
                    requestBuilder.set(CaptureRequest.CONTROL_ZOOM_RATIO, zoom);
                    CaptureRequest request = requestBuilder.build();
                    setRepeatingRequest(currentSession, request);
                } catch (CameraAccessException e) {
                    Ln.e("Camera error", e);
                }
            }
        });
    }

    public void zoomIn() {
        zoom(true);
    }

    public void zoomOut() {
        zoom(false);
    }

    private float clampZoom(float value) {
        assertCameraThread();
        if (zoomRange == null) {
            return value;
        }

        return zoomRange.clamp(value);
    }

    private void assertCameraThread() {
        assert Thread.currentThread() == cameraThread;
    }
}
