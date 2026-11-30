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

## License

[Apache License 2.0](LICENSE)
