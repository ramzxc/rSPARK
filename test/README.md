# RTL tests

Install Verilator >= 5.036 and `requirements.txt`. Run from the repository root:

```sh
make -C test
python3 -m cocotb_tools.check_results test/results.xml
```

- The default test uses the Tiny Tapeout wrapper with the current FP8 RTL
  from `src/sources.f` and the 1 KiB OpenRAM functional model. It checks QPI
  boot, UART input, DMA, FP8 execution,
  and UART output. The bench is in `rtl/tb/` and the QPI models are in
  `rtl/models/`.

Build outputs default to `/tmp`; the default test writes `test/results.xml`.
`BUILD=/tmp/another-build` selects a different build directory.

`GATES=yes` selects the routed netlists and PDK cell models. It runs the
wrapper smoke test with the packaged macro's UART configuration. This uses
the `gate_level_netlist.v` produced by the Tiny Tapeout flow.

The 1 KiB behavioral SRAM model retains read data while deselected so the
RTL can sample it two clocks after launch. Electrical validation uses the
separate extracted SRAM netlist and HSPICE.

## Bishop EGRU benchmark

The 1 KiB RTL was simulated at 50 MHz with a 434-clock UART bit period
(about 115.2 kbaud). Each of two Bishop sequences contained four frames
of 184 input bytes, sent 20 ms apart. All eight outputs and their
recurrent states matched the FP8 reference. Time from the start of the
first input byte to output reception ranged from 29.35 to 34.39 ms.
