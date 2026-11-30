# Auto albums

`pool index` sorts every photo into an album when it is sure, in about 2.5 s for 49,000 photos, from vectors it already has:

```bash
pool categories
```

```bash
pool search --category nature --place Bali --limit 20
```

Screenshots use a classifier trained on screenshots (Message, Receipt, Music, Article, twitter_post…). Other photos use a small head trained on 9,384 photos labelled by a decision model (People, Selfie, City, Sport, Document, Food, Nature, Product, Art, Animal…): on held-out photos it agrees with the labeller 92.9% of the time, and 95.2% inside albums. Both come with the default model: the classifier from Pool's model server, pinned by checksum in the code, and the head, Pool's own 37 KB file, once from Pool's public Hugging Face repository `poolday/pool-photo-categories`, pinned by revision and checked by SHA-256. If that download fails, `pool index` warns, labels only screenshots, and tries again on its next run. Per album on the held-out photos:

| Album | Precision | Recall | Held-out photos |
|---|---|---|---|
| Screenshot | 0.97 | 0.96 | 443 |
| People | 0.94 | 0.84 | 239 |
| Selfie | 0.93 | 0.93 | 236 |
| Document | 0.98 | 0.89 | 124 |
| City | 0.93 | 0.93 | 106 |
| Sport | 0.97 | 0.85 | 73 |
| Graphic | 0.89 | 0.96 | 69 |
| Interior | 0.94 | 0.67 | 45 |
| Product | 0.97 | 0.78 | 40 |
| Nature | 1.00 | 0.92 | 36 |
| Food | 0.96 | 0.90 | 29 |
| Art | 0.89 | 0.67 | 24 |
| Animal | 1.00 | 0.90 | 21 |
| Vehicle, Concert, Plant, Receipt | 1.00 | 0.60 to 0.75 | 3 to 10 each |

The numbers measure agreement with the decision model, not with a person, and come from one library, so the four small albums have too few examples to trust. "Screenshot" is not an album: a photo the head is sure is a screen capture saved without the screenshot flag goes to the screenshot classifier instead.

A photo is in an album only when the classifier is sure, so an album is a precise shortlist and not every such photo. For completeness, search with text.
