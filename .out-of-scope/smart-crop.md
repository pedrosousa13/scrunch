# Smart crop

Scrunch does not crop an image to its "most interesting part" with saliency detection.

## Why this is out of scope

Scrunch's product bar is to be as simple as competitors (the maintainer's rule from #211): a
feature earns its place only when most users gain something they can see, with no new setting
to learn. A saliency crop guesses what the user wants to keep. When it guesses wrong, the user
has to undo and crop by hand anyway, so the feature adds a control and a model without saving
work for most people.

Cropping to a size or an aspect ratio the user picks (#118) covers the clear need without the
guess.

## Prior requests

- #123: "Smart-crop to keep the interesting part"
