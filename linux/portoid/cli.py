import sys

USAGE = """portoid                      open the launcher
portoid open <package>       open an app in a window
portoid screen | camera      the phone's screen, or its camera
portoid send <file|text>…    send files, a link or text to the phone
portoid call [number]        the dialler (nothing is dialled until you confirm)
portoid ring                 make the phone ring; again to stop
portoid settings | pair | quit"""


def run(argv):
    word = argv[0] if argv else ""
    if word == "viewer":
        from . import viewer
        return viewer.run(argv[1:])
    if word == "clipboard":
        from . import clipboard
        return clipboard.run(argv[1:])
    if word == "call-audio":
        from . import callaudio
        return callaudio.run(argv[1:])
    if word in ("-h", "--help", "help"):
        print(USAGE)
        return 0
    from . import launcher
    return launcher.run(argv)


def entry():
    sys.exit(run(sys.argv[1:]))
