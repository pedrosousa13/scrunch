# Cropping PDF margins for a device screen

Scrunch does not crop the margins of a PDF to fit a device screen.

## Why this is out of scope

Cropping margins changes how a document reads; it is a reading-layout task, not a size task.
It needs a choice of device or margin, and a check that no content gets cut. That is a new
control for a need few users bring to a compression tool. The product bar is to stay as simple
as competitors (#211), and this fails it.

## Prior requests

- #138: "Crop PDF margins for a device screen"
