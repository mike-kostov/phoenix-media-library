# Spec 08: Where a conversion is cropped

Status: done for 0.11.0, asked for by Mike on 2026-12-23.

A conversion that fills a box (`fit: :cover` or `:crop`, with a width and a
height) is cut from the middle of the image. A face or a product near the edge
is cut off, and nothing can change that.

For every image, the conversion says where:

```elixir
convert :thumb, width: 150, height: 150, fit: :cover, crop: :attention
```

| `crop:` | Kept |
|---|---|
| `:center` | The middle, the default, as before |
| `:attention` | The part that draws the eye: skin tones, strong colors, detail |
| `:entropy` | The part with the most detail |
| `{x, y}` | That point, as fractions of the width and height from the top left: `{0.5, 0.0}` is the top |

For one image, a person chooses the point:

```elixir
{:ok, media} = PhxMediaLibrary.set_focal_point(media, {0.3, 0.2})
{:ok, media} = PhxMediaLibrary.set_focal_point(media, nil)
```

Acceptance criteria:

1. Without `crop:` or a focal point, conversions are byte for byte what they
   were.
2. The point is as near the middle of the crop as the image's edges allow. The
   result has exactly the conversion's size, also for images smaller than it.
3. An image's focal point wins over `crop:`; `nil` removes it. It is in the
   image as shown, so in a phone photo after it is turned upright.
4. Setting it makes the cropped conversions again, in the background, with
   their sizes and placeholders. Others aren't touched, and nothing runs when
   the model has none.
5. The last point set wins, also when two jobs run at once.
6. `cache_bust: true` gives the conversions a new URL when they have been made
   with another point, as their files are replaced under the same names. Not
   before, or caches would keep the old file for the new URL.
7. Copies and moves keep it.
8. A `crop:` that isn't valid, or that can't do anything, raises when the
   conversion is built: in a `media_collections` block, when the model is
   compiled. A point outside the image is
   `{:error, {:invalid_focal_point, value}}`.

Where it is kept: `custom_properties["focal_point"]`, as
`%{"x" => 0.3, "y" => 0.2}`, so no migration. A new file may bring it, as
copies do; after that only `set_focal_point/2` changes it. `"cropped_at"` beside
it has the point each conversion's file was made with.

A custom image processor finds the point in `conversion.crop`.

Not included: a component to choose the point in the browser.
