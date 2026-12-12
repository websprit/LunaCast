#!/usr/bin/env python3
"""Two local Kubernetes relays with a disposable etcd v3 directory.

The first publisher must survive its initial ten-second lease. The second
relay only starts afterwards, so it cannot use a cached route. The relays
use QUIC/mTLS for their mesh. etcd HTTP is confined to the test network.
"""

import argparse
import json
import secrets
import signal
import time

from test_k8s_route_leases import Cluster, check, wait_for


class EtcdCluster(Cluster):
    def ctl(self, *args):
        result = self.run(self.etcd, "etcdctl", "--write-out=json", *args)
        return json.loads(result)

    def start(self):
        self.etcd = self.prefix + "-etcd"
        print("Starting", self.etcd, self.args.workers, "workers per node", flush=True)
        # The shared node fixture reads all four fields, regardless of backend.
        self.create("Secret", self.secret, stringData={
            key: secrets.token_hex(32) for key in
            ["CLUSTER_SECRET", "ADMIN_TOKEN", "CERT_SEED", "REDIS_PASSWORD"]
        })
        self.pod(self.etcd, self.args.etcd_image, [
            "etcd", "--data-dir=/tmp/etcd",
            "--listen-client-urls=http://0.0.0.0:2379",
            "--advertise-client-urls=http://$(POD_IP):2379",
        ], [dict(name="POD_IP", valueFrom=dict(fieldRef=dict(fieldPath="status.podIP")))],
            restartPolicy="Never")
        self.endpoint = "http://" + self.ip(self.etcd) + ":2379"
        wait_for("etcd leader", lambda: self.ctl("endpoint", "status")[0]["Status"].get("leader"))

    def route(self):
        suffix = ".".join(p.hex() for p in (b"room", b"tree-1", b"alice"))
        records = self.ctl("get", f"/lunacast/v1/routes/{suffix}@1").get("kvs", [])
        return records[0] if records else None

    def test(self):
        self.start()
        self.nodes([1], "etcd")
        first = wait_for("etcd route", self.route)
        lease = first.get("lease")
        check(lease, "route has no etcd lease")
        time.sleep(11)
        second = self.route()
        check(second and second.get("lease") == lease and
              second["create_revision"] == first["create_revision"] and
              second["mod_revision"] > first["mod_revision"],
              "route was not renewed continuously on the same etcd lease")
        ttl = self.ctl("lease", "timetolive", format(lease, "x"))
        check(ttl["granted-ttl"] == 10 and 0 < ttl["ttl"] <= 10, "unexpected etcd lease TTL")
        print("Origin route renewed after 11s, remaining TTL", ttl["ttl"],
              "seconds, revision", first["mod_revision"], "->", second["mod_revision"], flush=True)
        self.nodes([2], "etcd")
        print("Late join", self.subscribe((1, 2)), flush=True)
        check(self.stats(2)["pulls"] > 0, "no cross-Pod cascade pull")
        self.run(self.name(1), "touch", "/tmp/end")
        wait_for("origin withdrawal", lambda: self.route() is None and
                 self.stats(1)["origin.live"] == 0, timeout=8)
        check(self.ctl("lease", "timetolive", format(lease, "x"))["ttl"] > 0,
              "origin lease expired before explicit withdrawal")
        print("Origin withdrawn while node lease remains active", flush=True)
        print("K8S_ETCD_LEASES_OK", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--context", default="orbstack", choices=["orbstack"])
    parser.add_argument("--namespace", required=True)
    parser.add_argument("--image", required=True)
    parser.add_argument("--etcd-image", default="bitnamilegacy/etcd:3.5.13")
    parser.add_argument("--workers", type=int, default=1)
    cluster = EtcdCluster(parser.parse_args())
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        cluster.test()
    finally:
        cluster.cleanup()
