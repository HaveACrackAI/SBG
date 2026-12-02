# Imperial graphical reference subset

24 verified scrapbook crops from the existing US recognition collection. Image hashes, source hashes, source URLs, crop locations and quality labels are in examples.jsonl. The existing shape matcher can use 22; two sparse north-arrow crops fail its minimum-ink threshold. Low-resolution references remain explicitly labelled and all matches require source context and review.

The recognition algorithm is reused from backend/metric_reader/symbol_recognition.py without changing that reader. This folder supplies the Imperial database only. It is not an OCR weight update, a complete inventory of US architectural symbols, or proof of broad recognition accuracy.
