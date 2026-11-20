#!/usr/bin/env xonsh
import argparse
import csv
import io
import json
import math
import re
import shlex
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

$XONSH_SUBPROC_CMD_RAISE_ERROR = True
$XONSH_CAPTURE_ALWAYS = True


def analyze(output, *, trace_processor='trace_processor_shell'):
    output = Path(output)
    markers = re.findall(
        r'\bpid=(\d+) clock=CLOCK_BOOTTIME start_ns=(\d+) end_ns=(\d+) iterations=(\d+)(?=\s|$)',
        (output / 'benchmark.log').read_text(),
    )
    if len(markers) != 1:
        raise ValueError('Expected exactly one CLOCK_BOOTTIME measurement marker')
    pid, start, end, iterations = map(int, markers[0])
    if pid <= 0 or end <= start or iterations != 1:
        raise ValueError('Expected one iteration with a positive PID and duration')
    query = f"""INCLUDE PERFETTO MODULE wattson.aggregation;
CREATE PERFETTO TABLE sync_window AS
SELECT 0 AS period_id, {start} + ts - clock_value AS ts, {end - start} AS dur
FROM clock_snapshot WHERE clock_id = 6 LIMIT 1;

SELECT w.dur / 1e9 AS duration_s,
       SUM(a.total_mws) AS energy_mj,
       SUM(a.total_mws) * 1e9 / w.dur AS avg_power_mw,
       w.ts >= trace_start() AND w.ts + w.dur <= trace_end() AS complete_window,
       (SELECT COALESCE(SUM(value), 0) FROM stats WHERE severity = 'data_loss') AS data_loss_events,
       (SELECT COALESCE(SUM(value), 0) FROM stats WHERE severity = 'error') AS error_events,
       (SELECT MAX(ts-clock_value)-MIN(ts-clock_value) FROM clock_snapshot WHERE clock_id = 6) AS clock_offset_change_ns,
       (SELECT COALESCE(SUM(value), 0) FROM stats WHERE name = 'ftrace_setup_errors') AS ftrace_setup_notices
FROM sync_window w
LEFT JOIN wattson_threads_aggregation!(sync_window) a
  ON a.period_id = w.period_id AND a.pid = {pid}
GROUP BY w.period_id, w.ts, w.dur;
"""
    (output / 'query.sql').write_text(query)
    result = $(@(trace_processor) -q @(str(output / 'query.sql')) @(str(output / 'trace.perfetto-trace'))).strip() + '\n'
    (output / 'result.csv').write_text(result)
    rows = list(csv.DictReader(io.StringIO(result)))
    if len(rows) != 1:
        raise ValueError('Expected one Wattson result; check the trace clock snapshots')
    row = rows[0]
    if row['complete_window'] != '1' or any(
        row[key] != '0' for key in ('data_loss_events', 'error_events', 'clock_offset_change_ns')
    ):
        raise ValueError(f'Invalid trace coverage, events, or clock: {row}')
    for key in ('duration_s', 'energy_mj', 'avg_power_mw'):
        value = float(row[key])
        if not math.isfinite(value) or value <= 0:
            raise ValueError(f'Invalid Wattson {key}: {row[key]}')
    return row


def measure(output, command, *, serial=None, model=None, config=None, trace_processor='trace_processor_shell'):
    output = Path(output)
    output.mkdir(parents=True)
    adb = ['adb'] + (['-s', serial] if serial else [])
    boot = $(@(adb) shell cat /proc/sys/kernel/random/boot_id).strip()
    if model:
        actual = $(@(adb) shell getprop ro.product.model).strip()
        if actual != model:
            raise ValueError(f'Expected device model {model!r}, got {actual!r}')
    fingerprint = $(@(adb) shell getprop ro.build.fingerprint).strip()
    (output / 'device.txt').write_text(f'{fingerprint}\n{boot}\n')
    config = Path(config) if config is not None else Path(__file__).with_name('wattson.cfg')
    (output / 'wattson.cfg').write_text(config.read_text())
    session = f'joulock-{uuid.uuid4().hex}'
    benchmark_log = Path(f'.{session}.txt')
    command = ('set -o pipefail\n(\n'
               f'set -e\ntest -n {shlex.quote(boot)}\n'
               f'test "$(cat /proc/sys/kernel/random/boot_id)" = {shlex.quote(boot)}\n'
               'termux-wake-lock\ntrap termux-wake-unlock EXIT\n' + command + '\n'
               f') 2>&1 | tee {shlex.quote(str(benchmark_log))}\n')
    (output / 'command.sh').write_text(command)
    state = 'settings get global wifi_on; dumpsys battery; dumpsys thermalservice'
    (output / 'state-before.txt').write_text($(@(adb) shell @(state)))
    remote_trace = f'/data/misc/perfetto-traces/{session}.perfetto-trace'
    @(adb) shell perfetto --txt -c - @(f'--detach={session}') -o @(remote_trace) < @(str(output / 'wattson.cfg'))
    try:
        runner = Path(__file__).resolve().parent.parent / 'sync-run/run.xsh'
        benchmark = ![@error_ignore xonsh -DXONSH_SUBPROC_CMD_RAISE_ERROR=False @(str(runner)) @(command) 2>&1]
        (output / 'sync-run.log').write_text(benchmark.out)
        if benchmark_log.is_file():
            (output / 'benchmark.log').write_bytes(benchmark_log.read_bytes())
            benchmark_log.unlink()
        if benchmark.returncode:
            raise RuntimeError(f'sync-run failed with exit code {benchmark.returncode}')
    finally:
        try:
            @(adb) shell perfetto @(f'--attach={session}') --stop
        finally:
            @(adb) pull @(remote_trace) @(str(output / 'trace.perfetto-trace'))
            (output / 'state-after.txt').write_text($(@(adb) shell @(state)))
    return analyze(output, trace_processor=trace_processor)


def main():
    parser = argparse.ArgumentParser(description='Measure Android process energy using Wattson')
    subparsers = parser.add_subparsers(dest='action', required=True)
    run = subparsers.add_parser('run', help='Trace and analyze a shell command via ../sync-run and ./remote.toml')
    run.add_argument('--serial', help='ADB device serial')
    run.add_argument('--model', help='Required Android device model')
    run.add_argument('--config', type=Path, help='Custom Perfetto text configuration')
    run.add_argument('--output', type=Path, help='New measurement directory')
    run.add_argument('--trace-processor', default='trace_processor_shell')
    run.add_argument('command', help='Remote shell command emitting a CLOCK_BOOTTIME measurement marker')
    saved = subparsers.add_parser('analyze', help='Reanalyze a saved measurement directory')
    saved.add_argument('output', type=Path)
    saved.add_argument('--trace-processor', default='trace_processor_shell')
    args = parser.parse_args()
    if args.action == 'analyze':
        result = analyze(args.output, trace_processor=args.trace_processor)
    else:
        stamp = datetime.now(timezone(timedelta(hours=9))).strftime('%Y%m%d-%H%M%S-%f')
        output = args.output or Path('results') / stamp
        print(f'results: {output}', flush=True)
        result = measure(output, args.command, serial=args.serial, model=args.model,
                         config=args.config, trace_processor=args.trace_processor)
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
