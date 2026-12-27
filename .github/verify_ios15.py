"""Check the actual launch images, not just IPHONEOS_DEPLOYMENT_TARGET."""

import plistlib
import struct
import sys
import zipfile

APP = 'Payload/Swipterm.app/'
IMAGES = ('Swipterm', 'Frameworks/SwiptermRuntime.framework/SwiptermRuntime',
          'Frameworks/SwiptermSupport.framework/SwiptermSupport')
LC_BUILD_VERSION = 0x32
LC_LOAD_WEAK_DYLIB = 0x80000018
LOADS = {0xC, LC_LOAD_WEAK_DYLIB, 0x8000001F, 0x80000023}
# Not shipped in iOS 15.5; optional references are fine.
NEWER = {'libswiftXPC.dylib', 'libswiftSpatial.dylib', 'libswiftObservation.dylib',
         'Charts', 'CoreTransferable'}


def require(value, message):
    if not value:
        raise ValueError(message)


def check_image(name, data):
    # The three startup images are thin arm64 in the device archive.
    magic, arch, _, kind, count, size = struct.unpack_from('<6I', data)
    require((magic, arch) == (0xFEEDFACF, 0x0100000C), f'{name}: expected arm64')
    require(kind == (2 if name == 'Swipterm' else 6), f'{name}: wrong Mach-O type')
    pos = 32
    end = pos + size
    require(end <= len(data), f'{name}: incomplete load commands')
    found_version = False
    required = set()
    for _ in range(count):
        cmd, length = struct.unpack_from('<II', data, pos)
        require(length >= 8 and pos + length <= end, f'{name}: bad load command')
        if cmd == LC_BUILD_VERSION:
            platform, minimum = struct.unpack_from('<II', data, pos + 8)
            require(platform == 2 and 0 < minimum <= 0x0F0500,
                    f'{name}: incompatible platform or minimum iOS')
            found_version = True
        if cmd in LOADS:
            offset, = struct.unpack_from('<I', data, pos + 8)
            require(24 <= offset < length, f'{name}: invalid library name')
            lib = data[pos+offset:pos+length].split(b'\0', 1)[0].decode()
            if cmd != LC_LOAD_WEAK_DYLIB:
                required.add(lib.rsplit('/', 1)[-1])
        pos += length
    require(found_version and pos == end and required, f'{name}: unexpected image')
    require(not required & NEWER, f'{name}: incompatible strong loads {sorted(required & NEWER)}')
    # Also fail if the original Swift dictionary getter remains in a weakly linked image.
    require(b'_$s3XPC0A16_TYPE_DICTIONARYs13OpaquePointerVvg' not in data,
            f'{name}: Swift XPC dictionary getter still referenced')
    if name == 'Swipterm':
        require({'SwiptermRuntime', 'SwiptermSupport'} <= required, 'unexpected startup graph')
    print(f'{name}: arm64, iOS <= 15.5, no known incompatible strong loads')


def verify(path, build):
    with zipfile.ZipFile(path) as ipa:
        require(len(set(ipa.namelist())) == len(ipa.namelist()), 'duplicate ZIP entry')
        info = plistlib.loads(ipa.read(APP + 'Info.plist'))
        require(info['CFBundleIdentifier'] == 'io.nekohasekai.swipterm', 'wrong bundle ID')
        require(info['CFBundleExecutable'] == 'Swipterm', 'wrong executable')
        require(info['CFBundleShortVersionString'] == '0.2.1', 'wrong version')
        require(info['CFBundleVersion'] == build, 'unexpected build number')
        v = tuple(map(int, info['MinimumOSVersion'].split('.')))
        require(v <= (15, 5, 0), 'minimum OS above 15.5')
        for image in IMAGES:
            check_image(image, ipa.read(APP + image))
        require(ipa.testzip() is None, 'damaged archive')
        print(f'Checked Swipterm 0.2.1 ({build}). Device launch still needs testing.')


if __name__ == '__main__':
    verify(sys.argv[1], sys.argv[2])
