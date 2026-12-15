#!/usr/bin/env python3
"""Convert v2fly geosite.dat / geoip.dat into mosdns text lists.

mosdns 5.3.3 only reads plain-text domain and CIDR files; it has no reader for
the protobuf .dat format. This script decodes the two files and writes the
lists that /etc/mosdns/config.yaml references.

  ./scripts/build-geodata.py --geosite geosite.dat --geoip geoip.dat \
      --out files/etc/mosdns/rule
"""
import argparse
import os
import sys


def read_varint(buf, pos):
    value = 0
    shift = 0
    while True:
        if pos >= len(buf):
            raise ValueError("truncated varint")
        byte = buf[pos]
        pos += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, pos
        shift += 7
        if shift > 63:
            raise ValueError("varint too long")


def parse_message(buf):
    """Split a protobuf message into (field_number, wire_type, payload) items."""
    pos = 0
    items = []
    while pos < len(buf):
        key, pos = read_varint(buf, pos)
        field = key >> 3
        wire = key & 0x07
        if wire == 0:
            value, pos = read_varint(buf, pos)
            items.append((field, wire, value))
        elif wire == 2:
            length, pos = read_varint(buf, pos)
            items.append((field, wire, buf[pos:pos + length]))
            pos += length
        elif wire == 1:
            items.append((field, wire, buf[pos:pos + 8]))
            pos += 8
        elif wire == 5:
            items.append((field, wire, buf[pos:pos + 4]))
            pos += 4
        else:
            raise ValueError("unsupported wire type %d" % wire)
    return items


DOMAIN_PLAIN, DOMAIN_REGEX, DOMAIN_SUFFIX, DOMAIN_FULL = 0, 1, 2, 3


def dashes_to_dot(value):
    # v2fly stores "www.google.com" verbatim; older lists used dashes for dots.
    return value


def geosite_entries(path, wanted):
    # v2fly stores the tags upper-cased ("CN", "GEOLOCATION-!CN", ...).
    normalized = {tag.upper(): tag for tag in wanted}
    with open(path, "rb") as handle:
        data = handle.read()
    result = {tag: [] for tag in wanted}
    for field, wire, payload in parse_message(data):
        if field != 1 or wire != 2:
            continue
        code = ""
        domains = []
        for sub_field, sub_wire, sub_payload in parse_message(payload):
            if sub_field == 1 and sub_wire == 2:
                code = sub_payload.decode("utf-8")
            elif sub_field == 2 and sub_wire == 2:
                dtype, value = DOMAIN_SUFFIX, ""
                for dom_field, dom_wire, dom_payload in parse_message(sub_payload):
                    if dom_field == 1 and dom_wire == 0:
                        dtype = dom_payload
                    elif dom_field == 2 and dom_wire == 2:
                        value = dom_payload.decode("utf-8")
                if value:
                    domains.append((dtype, value))
        if code:
            tag = normalized.get(code.upper())
            if tag is not None:
                result[tag].extend(domains)
    return result


def write_geosite(entries, path):
    lines = []
    for dtype, value in entries:
        value = dashes_to_dot(value)
        if dtype == DOMAIN_PLAIN or dtype == DOMAIN_SUFFIX:
            lines.append(value)
        elif dtype == DOMAIN_FULL:
            lines.append("full:" + value)
        elif dtype == DOMAIN_REGEX:
            lines.append("regexp:" + value)
    lines = sorted(set(lines))
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")
    return len(lines)


def write_geoip(entries, path):
    lines = set()
    for cidr, prefix, reverse in entries:
        if reverse:
            raise SystemExit("reverse-match geoip entries are not supported")
        if len(cidr) == 4:
            text = "%d.%d.%d.%d/%d" % (cidr[0], cidr[1], cidr[2], cidr[3], prefix)
        elif len(cidr) == 16:
            groups = ["%02x%02x" % (cidr[i], cidr[i + 1]) for i in range(0, 16, 2)]
            text = ":".join(groups) + "/%d" % prefix
        else:
            raise SystemExit("unexpected CIDR length %d" % len(cidr))
        lines.add(text)
    lines = sorted(lines)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")
    return len(lines)


def geoip_entries(path, wanted):
    normalized = {tag.upper(): tag for tag in wanted}
    with open(path, "rb") as handle:
        data = handle.read()
    result = {tag: [] for tag in wanted}
    for field, wire, payload in parse_message(data):
        if field != 1 or wire != 2:
            continue
        code = ""
        cidrs = []
        reverse = False
        for sub_field, sub_wire, sub_payload in parse_message(payload):
            if sub_field == 1 and sub_wire == 2:
                code = sub_payload.decode("utf-8")
            elif sub_field == 2 and sub_wire == 2:
                ip, prefix = b"", 0
                for cidr_field, cidr_wire, cidr_payload in parse_message(sub_payload):
                    if cidr_field == 1 and cidr_wire == 2:
                        ip = cidr_payload
                    elif cidr_field == 2 and cidr_wire == 0:
                        prefix = cidr_payload
                cidrs.append((ip, prefix, reverse))
            elif sub_field == 3 and sub_wire == 0:
                reverse = sub_payload != 0
                if reverse and cidrs:
                    cidrs = [(ip, prefix, True) for ip, prefix, _ in cidrs]
        if code:
            tag = normalized.get(code.upper())
            if tag is not None:
                result[tag].extend(cidrs)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--geosite", required=True)
    parser.add_argument("--geoip", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    os.makedirs(args.out, exist_ok=True)
    site_tags = {
        "cn": "geosite_cn.txt",
        "geolocation-!cn": "geosite_geolocation-!cn.txt",
        "category-ads-all": "geosite_category-ads-all.txt",
    }
    sites = geosite_entries(args.geosite, site_tags)
    for tag, name in site_tags.items():
        count = write_geosite(sites[tag], os.path.join(args.out, name))
        print("%s: %d entries" % (name, count), file=sys.stderr)

    ips = geoip_entries(args.geoip, {"cn": "geoip_cn.txt"})
    count = write_geoip(ips["cn"], os.path.join(args.out, "geoip_cn.txt"))
    print("geoip_cn.txt: %d prefixes" % count, file=sys.stderr)


if __name__ == "__main__":
    main()
