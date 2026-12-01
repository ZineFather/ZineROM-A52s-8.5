#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2020 nlscc
# Copyright (C) 2024 Azkali
#
# Minimal Samsung Smart-FUS client with selective ZIP member download.
#
# The classic FUS endpoints require an IMEI/TAC and reject newer models. Samsung's Smart FUS
# protocol authenticates the server nonce with a fixed AES key instead, so it works without a
# device identity. Firmware packages are AES-128-ECB encrypted whole-file ZIPs; this client
# reads the ZIP directory over HTTP Range requests and fetches only AP and/or BL, which avoids
# storing the 10+ GB CSC/CP/USERDATA members on a small build volume.
#
# The FUS request format and AES key are derived from samloader and samloader-rs/Bifrost:
#   https://github.com/Azkali/samloader
#   https://github.com/topjohnwu/samloader-rs
#   https://github.com/zacharee/Bifrost
#
# Requires: requests, pycryptodomex

import argparse
import binascii
import hashlib
import io
import json
import os
import sys
import time
import xml.etree.ElementTree as ET
import zipfile
import zlib

import requests
from Cryptodome.Cipher import AES

FUS_HOST = "https://neofussvr.sslcs.cdngc.net/"
DOWNLOAD_HOST = "http://cloud-neofussvr.samsungmobile.com/NF_SmartDownloadBinaryForMass.do"
AUTH_KEY = bytes(
    [
        0x42, 0x2E, 0x73, 0x73, 0x36, 0x17, 0xAE, 0x2B,
        0x19, 0x89, 0x40, 0xFD, 0x4E, 0x32, 0xB0, 0xA5,
    ]
)


def log(message):
    sys.stderr.write(message + "\n")
    sys.stderr.flush()


def getauth(nonce):
    block = bytearray(b"0" * 16)
    raw = nonce.encode()
    block[: min(len(raw), 16)] = raw[:16]
    return binascii.hexlify(AES.new(AUTH_KEY, AES.MODE_ECB).encrypt(bytes(block))).decode()


class FUSClient:
    def __init__(self):
        self.nonce = ""
        self.auth = ""
        self.sess = requests.Session()
        self.info = None
        self._request("NF_SmartDownloadGenerateNonce.do")

    def authorize(self, info=None):
        """Generate a fresh nonce and (re)authorize the current binary.

        Smart FUS nonces expire while a multi-gigabyte member is being written, so
        the client must refresh authorization between members and mid-download.
        """
        if info is not None:
            self.info = info
        self._request("NF_SmartDownloadGenerateNonce.do")
        if self.info is not None:
            self._request(
                "NF_SmartDownloadBinaryInitForMass.do",
                init_request(
                    self.info["BINARY_NAME"],
                    self.info["version"],
                    self.info["model_type"],
                    self.info["region"],
                    self.nonce,
                ),
            )

    def _headers(self):
        return {
            "Authorization": 'FUS nonce="%s", signature="%s", nc="", type="", realm="", newauth="1"'
            % (self.nonce, self.auth),
            "User-Agent": "SMART 2.0",
            "Accept": "application/xml",
        }

    def _request(self, path, data=""):
        headers = self._headers()
        if data:
            headers["Content-Type"] = "application/xml"
        resp = self.sess.post(FUS_HOST + path, data=data, headers=headers, timeout=(30, 180))
        if resp.headers.get("NONCE"):
            self.nonce = resp.headers["NONCE"]
            self.auth = getauth(self.nonce)
        resp.raise_for_status()
        return resp.text

    def _download_headers(self, start, end=None):
        headers = {
            "Authorization": 'FUS nonce="%s", signature="%s", nc="", type="", realm="", newauth="1"'
            % (self.nonce, self.auth),
            "User-Agent": "SMART 2.0",
        }
        if start > 0:
            headers["Range"] = "bytes=%d-" % start
        if end is not None:
            headers["Range"] = "bytes=%d-%d" % (start, end)
        return headers

    def downloadfile(self, filename, start=0, end=None, auth_retries=2):
        for attempt in range(auth_retries + 1):
            resp = self.sess.get(
                DOWNLOAD_HOST + "?file=" + filename,
                headers=self._download_headers(start, end),
                stream=True,
                timeout=(30, 600),
            )
            if resp.status_code == 401 and attempt < auth_retries and self.info is not None:
                resp.close()
                log(
                    "FUS authorization expired; refreshing session (%d/%d)"
                    % (attempt + 1, auth_retries)
                )
                self.authorize()
                continue
            break
        resp.raise_for_status()
        if start > 0 and resp.status_code != 206:
            resp.close()
            raise RuntimeError(
                "FUS ignored the Range request for %s (HTTP %d)" % (filename, resp.status_code)
            )
        content_range = resp.headers.get("Content-Range", "")
        if start > 0 and not content_range.startswith("bytes %d-" % start):
            resp.close()
            raise RuntimeError(
                "FUS returned an unexpected Content-Range for %s: %s" % (filename, content_range)
            )
        return resp


def download_span(client, filename, start, length, retries=5):
    """Fetch one bounded, block-aligned encrypted range, retrying without losing prior spans."""
    end = start + length - 1
    last_error = None
    for attempt in range(retries + 1):
        resp = None
        try:
            resp = client.downloadfile(filename, start, end=end)
            data = bytearray()
            for chunk in resp.iter_content(chunk_size=1 << 20):
                if chunk:
                    data.extend(chunk)
                    if len(data) > length:
                        raise RuntimeError(
                            "FUS returned more than the requested byte range %d-%d" % (start, end)
                        )
            if len(data) != length:
                raise requests.exceptions.ConnectionError(
                    "Short FUS range %d-%d: received %d of %d bytes"
                    % (start, end, len(data), length)
                )
            return bytes(data)
        except (requests.RequestException, RuntimeError) as exc:
            last_error = exc
            if attempt < retries:
                log(
                    "FUS range %d-%d failed (%s); retrying span (%d/%d)"
                    % (start, end, exc, attempt + 1, retries)
                )
                if client.info is not None:
                    client.authorize()
                time.sleep(min(2 ** (attempt + 1), 30))
        finally:
            if resp is not None:
                resp.close()
    raise RuntimeError("FUS range %d-%d failed after retries: %s" % (start, end, last_error))


def logiccheck(inp, nonce):
    return "".join(inp[ord(c) & 0xF] if (ord(c) & 0xF) < len(inp) else "." for c in nonce)


def xml_request(version, model, region, nonce):
    root = ET.Element("FUSMsg")
    hdr = ET.SubElement(root, "FUSHdr")
    for tag, text in (("ProtoVer", "1.0"), ("SessionID", "0"), ("MsgID", "1")):
        ET.SubElement(hdr, tag).text = text
    body = ET.SubElement(root, "FUSBody")
    put = ET.SubElement(body, "Put")
    ET.SubElement(put, "CmdID").text = "1"
    for tag, value in (
        ("ACCESS_MODE", 1),
        ("BINARY_NATURE", 1),
        ("REQUEST_TYPE", 2),
        ("LOGIC_CHECK", logiccheck(version, nonce)),
        ("BINARY_SW_VERSION", version),
        ("BINARY_LOCAL_CODE", region),
        ("BINARY_MODEL_NAME", model),
    ):
        ET.SubElement(ET.SubElement(put, tag), "Data").text = str(value)
    get = ET.SubElement(body, "Get")
    ET.SubElement(get, "CmdID").text = "2"
    ET.SubElement(get, "BINARY_SW_VERSION")
    return ET.tostring(root)


def init_request(filename, version, model_type, region, nonce):
    root = ET.Element("FUSMsg")
    hdr = ET.SubElement(root, "FUSHdr")
    for tag, text in (("ProtoVer", "1.0"), ("SessionID", "0"), ("MsgID", "1")):
        ET.SubElement(hdr, tag).text = text
    body = ET.SubElement(root, "FUSBody")
    put = ET.SubElement(body, "Put")
    ET.SubElement(put, "CmdID").text = "1"
    check = filename[len(filename) - 25: len(filename) - 9]
    for tag, value in (
        ("BINARY_NAME", filename),
        ("BINARY_SW_VERSION", version),
        ("DEVICE_LOCAL_CODE", region),
        ("DEVICE_MODEL_TYPE", model_type),
        ("LOGIC_CHECK", logiccheck(check, nonce)),
    ):
        ET.SubElement(ET.SubElement(put, tag), "Data").text = str(value)
    return ET.tostring(root)


def parse_kv(text):
    root = ET.fromstring(text)
    status = root.find("./FUSBody/Results/Status")
    kv = {}
    for elem in root.iter():
        data = elem.find("Data")
        if data is not None and data.text is not None:
            kv[elem.tag] = data.text
    kv["__status__"] = status.text if status is not None else "missing"
    return kv


def get_info(client, version, model, region):
    kv = parse_kv(
        client._request(
            "NF_SmartDownloadBinaryInform.do",
            xml_request(version, model, region, client.nonce),
        )
    )
    if kv["__status__"] not in ("200", "S00"):
        raise SystemExit(
            "BinaryInform failed for %s/%s/%s: status=%s"
            % (model, region, version, kv["__status__"])
        )
    version = kv.get("BINARY_SW_VERSION") or kv.get("LATEST_FW_VERSION")
    logicval = kv.get("LOGIC_VALUE_FACTORY") or kv.get("LOGIC_VALUE_HOME")
    if not version or not logicval:
        raise SystemExit("BinaryInform response is missing the version or logic value")
    key = hashlib.md5(logiccheck(version, logicval).encode()).digest()
    kv["version"] = version
    kv["key"] = key
    kv["size"] = int(kv["BINARY_BYTE_SIZE"])
    kv["model_type"] = kv.get("DEVICE_MODEL_TYPE", "")
    kv["region"] = kv.get("BINARY_LOCAL_CODE", region)
    return kv


class RangeFile(io.RawIOBase):
    def __init__(self, client, path, filename, key, size, block=1 << 20):
        self.client = client
        self.path = path
        self.filename = filename
        self.cipher = AES.new(key, AES.MODE_ECB)
        self.size = size
        self.block = block
        self.cache_start = 0
        self.cache = b""
        self.pos = 0
        self.requests = 0

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, offset, whence=io.SEEK_SET):
        if whence == io.SEEK_SET:
            self.pos = offset
        elif whence == io.SEEK_CUR:
            self.pos += offset
        elif whence == io.SEEK_END:
            self.pos = self.size + offset
        return self.pos

    def _load(self, start, length):
        align = start - (start % 16)
        shift = start - align
        need = ((length + shift + 15) // 16) * 16
        need = min(need, self.size - align)
        resp = self.client.downloadfile(self.path + self.filename, align)
        try:
            data = b""
            for chunk in resp.iter_content(chunk_size=1 << 20):
                data += chunk
                if len(data) >= need:
                    break
        finally:
            resp.close()
        data = self.cipher.decrypt(data[: (len(data) // 16) * 16])
        self.requests += 1
        return data[shift: shift + length]

    def readinto(self, b):
        remaining = self.size - self.pos
        if remaining <= 0:
            return 0
        n = min(len(b), remaining)
        if self.pos < self.cache_start or self.pos + n > self.cache_start + len(self.cache):
            self.cache_start = self.pos
            self.cache = self._load(self.pos, max(n, self.block))
        off = self.pos - self.cache_start
        chunk = self.cache[off: off + n]
        b[: len(chunk)] = chunk
        self.pos += len(chunk)
        return len(chunk)


def extract_member(client, info, member, out_path):
    rf = RangeFile(client, info["MODEL_PATH"], info["BINARY_NAME"], info["key"], info["size"])
    zf = zipfile.ZipFile(rf)
    try:
        zi = zf.getinfo(member)
    except KeyError:
        raise SystemExit("Member not found: %s" % member)
    if zi.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
        raise SystemExit("Unsupported ZIP compression for %s: %d" % (member, zi.compress_type))

    # The ZIP local header gives the start of the encrypted member data. Align down to the
    # AES block boundary; the extra bytes are discarded before decompression.
    rf.seek(zi.header_offset)
    header = rf.read(30)
    if header[:4] != b"PK\x03\x04":
        raise SystemExit("Bad local header for %s" % member)
    nlen = int.from_bytes(header[26:28], "little")
    elen = int.from_bytes(header[28:30], "little")
    data_off = zi.header_offset + 30 + nlen + elen
    align = data_off - (data_off % 16)
    skip = data_off - align
    total = skip + zi.compress_size
    total = ((total + 15) // 16) * 16

    log("Downloading %s (%d bytes compressed)..." % (member, zi.compress_size))
    cipher = AES.new(info["key"], AES.MODE_ECB)
    decomp = zlib.decompressobj(-15) if zi.compress_type == zipfile.ZIP_DEFLATED else None
    crc = 0
    written = 0
    received = 0
    last_report = 0
    pending = b""
    data_remaining = zi.compress_size

    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    try:
        with open(out_path, "wb") as out:
            def emit(plain):
                nonlocal crc, written, pending
                if not plain:
                    return
                pending += plain
                if len(pending) < 65536:
                    return
                out.write(pending)
                crc = zlib.crc32(pending, crc)
                written += len(pending)
                pending = b""

            # FUS authorization and long HTTP streams can expire mid-transfer. Fetch bounded
            # AES-block-aligned ranges so a retry resumes at the failed span, not byte zero.
            span_size = 16 << 20
            while received < total:
                length = min(span_size, total - received)
                length -= length % 16
                if length == 0:
                    length = total - received
                encrypted = download_span(
                    client, info["MODEL_PATH"] + info["BINARY_NAME"], align + received, length
                )
                received += len(encrypted)
                dec = cipher.decrypt(encrypted[: (len(encrypted) // 16) * 16])
                if skip:
                    drop = min(skip, len(dec))
                    dec = dec[drop:]
                    skip -= drop
                if dec:
                    # The transfer is block-aligned and may include the next member's header.
                    # Feed the decompressor only the exact compressed member length.
                    dec = dec[:data_remaining]
                    data_remaining -= len(dec)
                    if dec:
                        if decomp is not None:
                            emit(decomp.decompress(dec))
                        else:
                            emit(dec)
                if received - last_report >= (256 << 20):
                    last_report = received
                    log("  %s: %d MiB downloaded" % (member, received >> 20))

            if pending:
                out.write(pending)
                crc = zlib.crc32(pending, crc)
                written += len(pending)
                pending = b""

            if decomp is not None:
                tail = decomp.flush()
                if tail:
                    out.write(tail)
                    crc = zlib.crc32(tail, crc)
                    written += len(tail)
    except BaseException:
        try:
            os.unlink(out_path)
        except OSError:
            pass
        raise

    if written != zi.file_size:
        try:
            os.unlink(out_path)
        except OSError:
            pass
        raise SystemExit("Size mismatch for %s: %d != %d" % (member, written, zi.file_size))
    if crc & 0xFFFFFFFF != zi.CRC:
        try:
            os.unlink(out_path)
        except OSError:
            pass
        raise SystemExit("CRC32 mismatch for %s" % member)
    log("Extracted %s (%d bytes)" % (member, written))


def main():
    parser = argparse.ArgumentParser(
        description="Download selected members of a Samsung Smart-FUS firmware package."
    )
    parser.add_argument("--model", required=True, help="device model, e.g. SM-A528B")
    parser.add_argument("--region", required=True, help="CSC/region, e.g. BTU")
    parser.add_argument("--version", required=True, help="AP/CSC/CP/BL tuple")
    parser.add_argument("--out-dir", help="directory for extracted .tar.md5 members")
    parser.add_argument(
        "--members",
        default="AP,BL",
        help="comma-separated member prefixes to extract (default: AP,BL)",
    )
    parser.add_argument("--list", action="store_true", help="list ZIP members")
    parser.add_argument("--json", action="store_true", help="print BinaryInform metadata as JSON")
    args = parser.parse_args()

    client = FUSClient()
    info = get_info(client, args.version, args.model, args.region)
    client.authorize(info)

    if args.json or args.list or not args.out_dir:
        out = {k: v for k, v in info.items() if k not in ("key", "__status__")}
        out["key"] = info["key"].hex()
        if args.json:
            print(json.dumps(out, indent=2))
        else:
            for k, v in out.items():
                print("%s=%s" % (k, v))

    if args.list:
        rf = RangeFile(client, info["MODEL_PATH"], info["BINARY_NAME"], info["key"], info["size"])
        zf = zipfile.ZipFile(rf)
        for zi in zf.infolist():
            print(
                "%s\tmethod=%d\tcsize=%d\tusize=%d\toff=%d"
                % (zi.filename, zi.compress_type, zi.compress_size, zi.file_size, zi.header_offset)
            )

    if args.out_dir:
        wanted = [m.strip() for m in args.members.split(",") if m.strip()]
        if not wanted:
            raise SystemExit("No member prefixes requested")
        rf = RangeFile(client, info["MODEL_PATH"], info["BINARY_NAME"], info["key"], info["size"])
        zf = zipfile.ZipFile(rf)
        names = [zi.filename for zi in zf.infolist()]
        for prefix in wanted:
            match = next((n for n in names if n.startswith(prefix + "_")), None)
            if not match:
                raise SystemExit("No member with prefix %s_ in %s" % (prefix, names))
            extract_member(client, info, match, os.path.join(args.out_dir, match))
        print("VERSION=" + info["version"])


if __name__ == "__main__":
    try:
        main()
    except requests.RequestException as exc:
        log("FUS request failed: %s" % exc)
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(130)
