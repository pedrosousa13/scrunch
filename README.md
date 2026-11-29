# Scrunch

A macOS image optimizer.

## Benchmarks

[2026-11-28: Scrunch, Clop and Squish](docs/benchmarks/2026-11-28.md) on the three engine fixtures, scored with one SSIMULACRA2 implementation. Rerun with `scripts/bench.sh` (see `bench/README.md`).

Headline: Scrunch does not beat Clop or Squish on size where the quality is comparable, and it is not faster than them without its time budget.

- At default settings Scrunch makes much bigger files, because its Balanced preset kept quality at SSIMULACRA2 90 or more when these fixtures were measured (it is 85 now, #29). On these fixtures that meant lossless PNGs (52 to 94% of the input) and an unchanged JPEG, while Clop and Squish wrote lossy files at 15 to 75% of the input, scoring 64 to 82. That view is not apples-to-apples.
- At about the same quality, Scrunch Smallest ties Clop's default on the photo PNG, is 9% bigger than Squish's default there, and loses to Clop on the synthetic screenshot (22% bigger at a lower score, with the app's 1 s budget).
- At the most aggressive settings, Clop and Squish make smaller files at much lower scores. The exception is the JPEG, where Squish ignored `-q` and its file is bigger than Scrunch Smallest.
- Losslessly, Scrunch and Squish are within 0.5% on PNG; Scrunch does not shrink JPEGs losslessly, and Squish saves 6%.
- Speed: with the app's 1 s budget Scrunch takes 0.05 to 1.07 s; Smallest on the PNGs hits the budget, which cuts the search short. With no budget it is slower than both competitors' defaults (1.6 to 3.2 s), except Balanced on the photo PNG.
