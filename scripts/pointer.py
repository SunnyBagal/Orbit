"""Where the pointer is, and putting it back there after a check has moved it. It never clicks."""

import ctypes


class Point(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


def graphics():
    return ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")


def where():
    """(x, y) from the top left corner of the main screen, or None if macOS doesn't say."""
    try:
        library = graphics()
        library.CGEventCreate.argtypes, library.CGEventCreate.restype = [ctypes.c_void_p], ctypes.c_void_p
        library.CGEventGetLocation.argtypes, library.CGEventGetLocation.restype = [ctypes.c_void_p], Point
        library.CFRelease.argtypes, library.CFRelease.restype = [ctypes.c_void_p], None
        event = library.CGEventCreate(None)
        if not event:
            return None
        spot = library.CGEventGetLocation(event)
        library.CFRelease(event)
        return spot.x, spot.y
    except (OSError, AttributeError):
        return None


def move(spot):
    """Only the place changes. macOS sends no event for it, so it needs no permission."""
    try:
        library = graphics()
        library.CGWarpMouseCursorPosition.argtypes = [Point]
        library.CGWarpMouseCursorPosition.restype = ctypes.c_int32
        library.CGWarpMouseCursorPosition(Point(*spot))
    except (OSError, AttributeError):
        pass
