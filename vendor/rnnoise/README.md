# RNNoise 0.2 (vendored)

Xiph.Org RNNoise v0.2 (BSD-3-Clause, see `COPYING`), from the official release tarball. Only the files needed for
`rnnoise_process_frame` with the built-in model are kept (no feature dumping, training, or x86 runtime dispatch).
voz's changes are marked `voz:` in `src/`: a minimal `config.h`, and a wider pitch correlation in `pitch.c`.
