# rSPARK

**Real-time Sparse Programmable Accelerator for Recurrent Inference with Matrix–Vector Kernels**

![Routed layout preview of the eight-MAC rSPARK design on a 4 × 4 Tiny Tapeout SKY130 tile](docs/assets/rspark-layout.png)

rSPARK runs sparse recurrent inference on streaming sensor data. It uses FP8 arithmetic and runs programmable workloads such as event-based GRU (EGRU) and fully connected layers.

The [packaged 4 × 4 tile](layout/final/) uses eight MACs and 1 KiB of on-chip SRAM.

In a brain–computer interface (BCI) benchmark, rSPARK decodes movement intent from recorded neural activity. Each input frame contains **184–187 channels**, depending on the non-human primate recording. The EGRU model predicts movement velocity along the **X and Y axes** and sends both FP8 values over UART.

rSPARK targets a new input frame every **20 ms (50 frames per second)**. At 50 MHz with 115.2 kbaud UART, the eight-MAC RTL matched the FP8 reference on **256 frames**, sent 20 ms apart across four sequences. End-to-end UART response time averaged **26.25 ms** and reached **29.27 ms** at its longest. [Benchmark details](test/README.md#bci-movement-decoding-benchmark)

[Design and pinout](docs/info.md) · [RTL tests](test/README.md)

## How data moves

![Animated data flow showing UART samples entering rSPARK, results returning over UART, and rSPARK exchanging data with on-chip SRAM and external QPI PSRAM](docs/assets/rspark-dataflow.gif)

rSPARK takes sensor frames over UART and sends inference results back over the same interface. It reads programs and weights from external QPI PSRAM. DMA moves data between PSRAM and on-chip SRAM, where the accelerator keeps inputs, weights, and partial sums.

The EGRU program and weights exceed the 64 KiB available from the Tiny Tapeout demo board's RP2040 SPI RAM emulator. The external PSRAM holds the full workload and uses four data lines in QPI mode. [Tiny Tapeout memory options](https://tinytapeout.com/specs/memory/)

We generated the **1 KiB SRAM** shown above with OpenRAM (128 words × 64 bits, one read/write port). It holds inputs, weights and partial sums in 64-bit words, with eight FP8 values per word. The controller registers requests on the falling edge of the core clock. The standalone macro passed Magic and KLayout DRC, and a 50 MHz HSPICE simulation with extracted parasitics wrote and read back all zeros and all ones across all 64 bits of far address 127.

## Inside the FP8 compute array

![Each input selects a column with 16 weights. Eight MAC lanes process the two groups of eight in turn. A zero skips both groups and leaves all 16 sums unchanged.](docs/assets/rspark-sparsity.gif)

The sequencer works **one weight column at a time**. It sends the same input value to all eight FP8 MACs and a different weight to each MAC. The eight products update their sums in **ACC SRAM**.

When the input is **0**, the chip skips the entire column for that sample. For a 256-neuron EGRU gate, this can skip **256 multiply–accumulates**. In a batch, samples with nonzero inputs share the loaded weights. If every sample has a zero at that position, the chip skips the whole weight fetch.

The sequencer checks eight recurrent-state values in one PSRAM read. It reuses those values for computation when they are nonzero, which saves another trip to PSRAM.

The program image builder generates an FP8 EGRU workload for PSRAM. [Program image builder](scripts/build_column_egru.py)

## Run the RTL test

With Python and Verilator 5.036 or later installed, run these commands from the repository root.

```sh
python3 -m pip install -r test/requirements.txt
make -C test
```

The wrapper test covers QPI boot, UART input and output, SRAM DMA, FP8 execution, and address bounds. [Eight-MAC benchmark details](test/README.md#bci-movement-decoding-benchmark)

## Tapeout flow

We reserved 16 tiles on Tiny Tapeout's TTSKY26e shuttle for a **4 × 4 design in SKY130**. The published OpenRAM macro and the SRAM22 layouts we evaluated produced DRC markers under our SKY130 checks. We generated a **1 KiB SRAM** with OpenRAM, checked its standalone layout, and verified far-address reads and writes at 50 MHz with Synopsys HSPICE using extracted parasitics. We integrated the SRAM as a hard macro.

We built the tile locally with Synopsys tools. Design Compiler mapped the RTL to the SKY130 high-density standard-cell library (`sky130_fd_sc_hd`), using its nominal Liberty timing model (TT, 1.8 V, 25 °C) in Synopsys `.db` format. [SkyWater SKY130 HD library](https://github.com/google/skywater-pdk-libs-sky130_fd_sc_hd)

IC Compiler II handled floorplanning, placement, clock-tree synthesis, and routing. We built its NDM reference libraries from the SKY130A LEF views and standard-cell `.db`, using the technology file from Bharath G. S.'s public SKY130 ICC2 flow. We aligned its placement site name (`unithd`) and Metal1–Metal4 wide-wire threshold (3.0 µm) with the technology LEF. For routing parasitics, we used Synopsys StarRC to convert the same project's nominal ITF into TLUPlus. [SKY130A library views from open_pdks](https://github.com/fossi-foundation/open-pdks/tree/master/sky130) · [Community ICC2 technology file and ITF](https://github.com/bharath19-gs/synopsys_ICC2flow_130nm/tree/3a0c7808342656e62839819e8185ade1d9d4f7ea/synopsys_skywater_flow_nominal)

To check the exported GDS in the same verification flow used for Tiny Tapeout submissions, we reused the Magic precheck script and KLayout rule deck used by Tiny Tapeout Actions. Both tools reported zero DRC violations, and Magic reported zero antenna violations. For LVS, Magic extracted the devices and connections directly from the GDS, and Netgen confirmed that the full tile, including the SRAM, matched the reference netlist. [Tiny Tapeout precheck sources](https://github.com/TinyTapeout/tt-support-tools/tree/21568ef7dc774bfadfd3ff6793f36f8437d088b2/precheck)

The design also passed the routing, placement legality, and power-grid DRC checks in Synopsys IC Compiler II. PrimeTime used the interconnect parasitics exported by IC Compiler II as SPEF and confirmed that the checked internal logic paths met setup and hold timing at 50 MHz.

We used OpenROAD PDNSim to estimate static IR drop on the power and ground rails and report segment currents for an electromigration (EM) review. Across the two supply connection scenarios we modeled, the worst drop was 18.3 mV on the 1.8 V rail and the worst ground rise was 19.6 mV.

We supplied the finished GDS, matching LEF, and gate-level Verilog netlist to Tiny Tapeout's [Custom GDS workflow](.github/workflows/gds.yaml) for packaging and Precheck.

## License

[Apache License 2.0](LICENSE)
