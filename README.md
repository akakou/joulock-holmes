# joulock-holmes

A tool for measuring the energy consumption of Android processes using Perfetto traces and Wattson.

## Requirements

- An Android device with ADB access and Perfetto support
- `xonsh`, `adb`, and `trace_processor_shell` (available via `nix-shell`)
- `../sync-run/run.xsh` and its remote execution environment
- `termux-wake-lock` / `termux-wake-unlock` on the device

## Usage

```sh
nix-shell
xonsh joulock_holmes.xsh run --output results/test '<command-to-measure>'
```

The command being measured must print **exactly one line** in the following format. Timestamps are in nanoseconds relative to `CLOCK_BOOTTIME`.

```text
pid=<PID> clock=CLOCK_BOOTTIME start_ns=<start-time> end_ns=<end-time> iterations=1
```

To reanalyze saved results:

```sh
xonsh joulock_holmes.xsh analyze results/test
```

Results are saved to the specified directory (default: `results/<timestamp>`). The `result.csv` file contains execution time (s), energy consumption (mJ), and average power (mW). Perfetto traces and execution logs are also saved.

## License

MIT License
