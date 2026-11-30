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

The wrapper smoke test and benchmark use the eight-MAC memory format,
with eight FP8 values per SRAM word.

`GATES=yes` selects the routed netlists and PDK cell models. It runs the
wrapper smoke test with the packaged macro's UART configuration. This uses
the `gate_level_netlist.v` produced by the Tiny Tapeout flow.

The 1 KiB behavioral SRAM model retains read data while deselected. The
current controller launches SRAM requests on the falling edge of the
core clock. Electrical validation uses the extracted SRAM netlist and
HSPICE.

## BCI movement decoding benchmark

The eight-MAC RTL at `875f464` was simulated at 50 MHz with a 434-clock
UART bit period (about 115.2 kbaud). Four sequences of 64 frames each
used 184–187 FP8 neural input values per frame. The frames in each
sequence arrived 20 ms apart. The reference check compared both
velocity components and the recurrent state for all 256 frames.

| RTL configuration | Frames matched | Mean UART response | Max UART response |
| --- | ---: | ---: | ---: |
| Four MACs, falling-edge SRAM interface (`4b564a9`) | 256 / 256 | 30.45 ms | 34.76 ms |
| Eight MACs, eight-value recurrent-state checks (`875f464`) | 256 / 256 | 26.25 ms | 29.27 ms |

Response time is measured from the start of the first input byte to
reception of the result. Each run used the 1 KiB SRAM behavioral model.

### Packaged 4 × 4 tile

For the layout in `layout/final/`, Magic and KLayout reported zero DRC
violations, the SRAM-inclusive extracted circuit matched the gate-level
netlist, and Magic reported zero antenna violations. Replacing the
project's diffusion and tap shapes in an archived shuttle placement gave
a minimum of 35.68% across 2,730 windows of 700 × 700 µm. All sampled
windows met the 33% minimum. The tile itself measured 27.89% and contains
4,947 decoupling cells.

Full-RC HSPICE replay with the routed eight-MAC SRAM interface is in
progress. The layout checks do not establish timing closure.
