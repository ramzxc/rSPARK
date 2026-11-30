# rSPARK

**Real-time Sparse Programmable Accelerator for Recurrent Inference with Matrix–Vector Kernels**

![rSPARK layout preview showing a routed 4 × 4 Tiny Tapeout SKY130 prototype with 1 KiB of on-chip SRAM](docs/assets/rspark-layout.png)

rSPARK runs sparse recurrent inference on streaming sensor data. It uses FP8 arithmetic and runs programmable workloads such as event-based GRU (EGRU) and fully connected layers.

rSPARK targets a new sensor frame every **20 ms (50 frames per second)**. At 50 MHz with 115.2 kbaud UART, two four-frame Bishop EGRU RTL runs returned the expected result for each frame. The longest time from UART input to output was 34.39 ms. [Benchmark details](test/README.md#bishop-egru-benchmark)

[Design and pinout](docs/info.md) · [RTL tests](test/README.md)

## How data moves

![Animated data flow showing UART samples entering rSPARK, results returning over UART, and rSPARK exchanging data with on-chip SRAM and external QPI PSRAM](docs/assets/rspark-dataflow.gif)

rSPARK takes sensor frames over UART and sends inference results back over the same interface. It reads programs and weights from external QPI PSRAM. DMA moves data between PSRAM and on-chip SRAM, where the accelerator keeps inputs, weights, and partial sums.

The EGRU program and weights exceed the 64 KiB available from the Tiny Tapeout demo board's RP2040 SPI RAM emulator. The external PSRAM holds the full workload and uses four data lines in QPI mode. [Tiny Tapeout memory options](https://tinytapeout.com/specs/memory/)

We generated the **1 KiB SRAM** shown above with OpenRAM (128 words × 64 bits, one read/write port). After local layout fixes, the macro passed standalone Magic and KLayout DRC. In a 50 MHz HSPICE simulation with extracted parasitics, we wrote and read back all zeros and all ones at far address 127, checking all 64 bits.

## Inside the FP8 compute array

![Each input selects one weight column, with one weight per MAC lane. A zero input skips the entire column and leaves all four sums in SRAM unchanged.](docs/assets/rspark-sparsity.gif)

The sequencer works **one weight column at a time**. It sends the same input value to all four FP8 MACs and a different weight to each MAC. The four products update their sums in **ACC SRAM**.

When the input is **0**, the chip skips the entire column for that sample. The animation shows four weights per column. For a 256-neuron EGRU gate, one zero can skip 256 multiply–accumulates. In a batch, the chip loads a column once for all samples with a nonzero input at that position. If every sample has a zero there, it skips the whole weight fetch.

The program image builder generates an FP8 EGRU workload for PSRAM. [Program image builder](scripts/build_column_egru.py)

## Run the RTL test

With Python and Verilator 5.036 or later installed, run these commands from the repository root.

```sh
python3 -m pip install -r test/requirements.txt
make -C test
```

The wrapper test covers QPI boot, UART input and output, SRAM DMA, FP8 execution, and address bounds.

## License

[Apache License 2.0](LICENSE)
