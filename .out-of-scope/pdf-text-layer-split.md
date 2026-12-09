# Splitting scanned PDFs into text and image layers

Scrunch does not split a scanned PDF into separate text and image layers (mixed raster content)
to shrink it harder.

## Why this is out of scope

The split needs page segmentation and a second compression pipeline per layer. It is a large,
specialised piece of compression work, and it would be one more option, off by default, that
most users never find. The product bar is to stay as simple as competitors (#211): PDF
shrinking should work well with no option to choose, and a mode that only helps scanned
documents does not meet that bar.

## Prior requests

- #137: "Shrink scanned PDFs harder with separate text layers"
