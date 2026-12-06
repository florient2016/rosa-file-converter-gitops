#!/usr/bin/env python3
"""Pick free CIDRs for the RDS subnets inside the cluster VPC.

Usage: pick-db-cidrs.py '<requested json list or "auto">' '<vpc cidrs json>' '<existing subnet cidrs json>'
Prints a JSON list of 2 CIDRs. Requested CIDRs are kept only if they are all
inside the VPC and free; otherwise free blocks are taken from the top of the VPC range.
"""
import ipaddress
import json
import sys

COUNT = 2


def main() -> int:
    requested_raw, vpc_raw, used_raw = sys.argv[1:4]
    vpcs = [ipaddress.ip_network(c) for c in json.loads(vpc_raw)]
    used = [ipaddress.ip_network(c) for c in json.loads(used_raw)]

    def free(net):
        return any(net.subnet_of(v) for v in vpcs) and not any(net.overlaps(u) for u in used)

    if requested_raw.strip() not in ("", "auto"):
        try:
            req = [ipaddress.ip_network(c) for c in json.loads(requested_raw)]
        except ValueError:
            req = []
        if len(req) >= COUNT and all(free(n) for n in req) and not req[0].overlaps(req[1]):
            print(json.dumps([str(n) for n in req]))
            return 0
        print(f"requested DB CIDRs {requested_raw} are outside the VPC or already used: picking free ones",
              file=sys.stderr)

    picked = []
    for vpc in vpcs:
        # /24 when the VPC is large enough, else /28 (smallest RDS-friendly block).
        prefix = 24 if vpc.prefixlen <= 22 else 28
        for cand in reversed(list(vpc.subnets(new_prefix=prefix))):
            if free(cand) and not any(cand.overlaps(p) for p in picked):
                picked.append(cand)
                if len(picked) == COUNT:
                    print(json.dumps([str(n) for n in picked]))
                    return 0
    print("no free CIDR left in the VPC for the database subnets", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
