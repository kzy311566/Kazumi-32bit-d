#!/usr/bin/env python3
"""Rewrite android:minSdkVersion in the binary AndroidManifest.xml of an APK.

Usage: patch_minsdk.py <input.apk> <output.apk> <minSdk>

AGP 9 no longer permits specifying minSdkVersion in the main manifest, and the
manifest merger keeps the highest minSdk declared by any dependency (Flutter's
embedding declares 24). This edits the compiled binary XML attribute in place
(same-size integer) so the shipped APK declares the requested floor.
"""
import struct
import sys
import zipfile

RES_XML_TYPE = 0x0003
RES_XML_START_ELEMENT_TYPE = 0x0102
RES_STRING_POOL_TYPE = 0x0001


def parse_string_pool(data, off):
    typ, hsize, size = struct.unpack_from('<HHI', data, off)
    if typ != RES_STRING_POOL_TYPE:
        raise ValueError('expected string pool')
    string_count, style_count, flags, strings_start, styles_start = struct.unpack_from('<IIIII', data, off + 8)
    offsets = struct.unpack_from('<%dI' % string_count, data, off + hsize)
    utf8 = bool(flags & 0x100)
    base = off + strings_start

    def get(i):
        p = base + offsets[i]
        if utf8:
            # UTF-8 string: char length (1-2 bytes), byte length (1-2 bytes)
            n = data[p]
            p += 2 if n & 0x80 else 1
            n = data[p]
            if n & 0x80:
                n = ((n & 0x7f) << 8) | data[p + 1]
                p += 2
            else:
                p += 1
            return data[p:p + n].decode('utf-8', 'replace')
        n = struct.unpack_from('<H', data, p)[0]
        p += 2
        if n & 0x8000:
            n = ((n & 0x7fff) << 16) | struct.unpack_from('<H', data, p)[0]
            p += 2
        return data[p:p + n * 2].decode('utf-16le', 'replace')

    return get


def patch_manifest(data, target):
    if struct.unpack_from('<H', data, 0)[0] != RES_XML_TYPE:
        raise ValueError('not a binary AndroidManifest.xml')
    hsize = struct.unpack_from('<H', data, 2)[0]
    total = struct.unpack_from('<I', data, 4)[0]
    off = hsize
    strings = None
    changed = 0
    while off < total:
        typ, chsize, csize = struct.unpack_from('<HHI', data, off)
        if csize == 0:
            break
        if typ == RES_STRING_POOL_TYPE:
            strings = parse_string_pool(data, off)
        elif typ == RES_XML_START_ELEMENT_TYPE and strings:
            ns_idx, name_idx = struct.unpack_from('<II', data, off + 16)
            name = strings(name_idx)
            if name == 'uses-sdk':
                attr_start = struct.unpack_from('<H', data, off + 16 + 8)[0]
                attr_size = struct.unpack_from('<H', data, off + 16 + 10)[0]
                attr_count = struct.unpack_from('<H', data, off + 16 + 12)[0]
                aoff = off + 16 + attr_start
                for i in range(attr_count):
                    a = aoff + i * attr_size
                    aname = strings(struct.unpack_from('<I', data, a + 4)[0])
                    if aname == 'minSdkVersion':
                        # Res_value: size u16, res0 u8, dataType u8, data u32
                        data_type = data[a + 15]
                        old = struct.unpack_from('<I', data, a + 16)[0]
                        if data_type != 0x10:
                            raise ValueError('unexpected minSdk value type 0x%02x' % data_type)
                        struct.pack_into('<I', data, a + 16, target)
                        print('minSdkVersion: %d -> %d' % (old, target))
                        changed += 1
        off += csize
    if changed != 1:
        raise ValueError('expected exactly one minSdkVersion attribute, changed %d' % changed)
    return data


def rewrite_apk(src, dst, new_manifest):
    with zipfile.ZipFile(src, 'r') as zin, zipfile.ZipFile(dst, 'w') as zout:
        for info in zin.infolist():
            data = zin.read(info.filename)
            if info.filename == 'AndroidManifest.xml':
                data = new_manifest
            zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            zi.compress_type = info.compress_type
            zi.external_attr = info.external_attr
            zout.writestr(zi, data)


def main():
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    src, dst, target = sys.argv[1], sys.argv[2], int(sys.argv[3])
    with zipfile.ZipFile(src) as z:
        manifest = z.read('AndroidManifest.xml')
    patched = patch_manifest(bytearray(manifest), target)
    rewrite_apk(src, dst, bytes(patched))
    print('wrote %s' % dst)
    return 0


if __name__ == '__main__':
    sys.exit(main())
