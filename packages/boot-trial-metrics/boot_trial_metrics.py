"""boot-trial-metrics: one system.boot_trial measurement to the local collector.

spec/features/rpi/rpi-bootloader.md, "Monitoring". Usage:
    boot-trial-metrics --socket PATH --env-tool PATH

The U-Boot environment is read with the host's own fw_printenv wrapper, so the device and
offsets are the bootloader module's; an unreadable environment is reported, not fatal.
"""
import argparse
import http.client
import os
import socket
import subprocess
import sys
import time

from opentelemetry.proto.collector.logs.v1.logs_service_pb2 import (
    ExportLogsServiceRequest,
    ExportLogsServiceResponse,
)
from opentelemetry.proto.common.v1.common_pb2 import (
    AnyValue,
    InstrumentationScope,
    KeyValue,
    KeyValueList,
)
from opentelemetry.proto.logs.v1.logs_pb2 import LogRecord, ResourceLogs, ScopeLogs
from opentelemetry.proto.resource.v1.resource_pb2 import Resource

NAME = "boot-trial-metrics"


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost")
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(self.path)


def value(v):
    if isinstance(v, bool):
        return AnyValue(bool_value=v)
    if isinstance(v, int):
        return AnyValue(int_value=v)
    return AnyValue(string_value=str(v))


def kv(pairs):
    return [KeyValue(key=k, value=value(v)) for k, v in pairs]


def varint(n):
    out = bytearray()
    while True:
        byte = n & 0x7F
        n >>= 7
        out.append(byte | (0x80 if n else 0))
        if not n:
            return bytes(out)


def set_event_name(record, name):
    """LogRecord.event_name is field 12 (OTLP proto 1.5); the receiver rejects records without
    it. The python binding in nixpkgs predates it, so the field goes in as raw wire bytes:
    protobuf keeps it as an unknown field and serializes it with the record."""
    data = name.encode()
    record.MergeFromString(bytes([12 << 3 | 2]) + varint(len(data)) + data)


def read_file(path):
    with open(path) as f:
        return f.read().strip()


def resolve(path):
    try:
        return os.path.realpath(path, strict=True)
    except OSError:
        return None


def env_int(tool, name):
    out = subprocess.run([tool, "-n", name], capture_output=True, text=True, timeout=30)
    if out.returncode != 0:
        return None
    try:
        return int(out.stdout.strip())
    except ValueError:
        return None


def collect(env_tool):
    body = []
    ua = env_int(env_tool, "upgrade_available")
    bc = env_int(env_tool, "bootcount")
    readable = ua is not None and bc is not None
    body.append(("fw_readable", readable))
    if readable:
        body.append(("upgrade_available", ua))
        body.append(("bootcount", bc))
    booted = resolve("/run/booted-system")
    body.append(("booted_system", booted or ""))
    body.append(("booted_is_normal", booted is not None and booted == resolve("/boot/normal")))
    body.append(("booted_is_fallback", booted is not None and booted == resolve("/boot/fallback")))
    return body


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", required=True)
    parser.add_argument("--env-tool", required=True)
    args = parser.parse_args()

    record = LogRecord(
        time_unix_nano=time.time_ns(),
        body=AnyValue(kvlist_value=KeyValueList(values=kv(collect(args.env_tool)))),
    )
    set_event_name(record, "system.boot_trial")
    request = ExportLogsServiceRequest(resource_logs=[ResourceLogs(
        resource=Resource(attributes=kv([
            ("service.name", NAME),
            ("host.name", read_file("/proc/sys/kernel/hostname")),
            ("boot_id", read_file("/proc/sys/kernel/random/boot_id")),
        ])),
        scope_logs=[ScopeLogs(scope=InstrumentationScope(name=NAME), log_records=[record])],
    )])

    conn = UnixHTTPConnection(args.socket)
    conn.request("POST", "/v1/logs", body=request.SerializeToString(),
                 headers={"Content-Type": "application/x-protobuf"})
    response = conn.getresponse()
    payload = response.read()
    if response.status != 200:
        print(f"{NAME}: collector answered {response.status}: {payload[:200]!r}", file=sys.stderr)
        return 1
    rejected = ExportLogsServiceResponse.FromString(payload).partial_success.rejected_log_records
    if rejected:
        print(f"{NAME}: collector rejected {rejected} record(s)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
