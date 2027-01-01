;;; Apache Tika's character-encoding model: from a text file's bytes, it says which encoding they are in.
;;; Read for this record: hashed-ngram.hng.provenance, beside the model in Tika's source and in its jar,
;;; tika-ml/tika-ml-chardetect/README.md, and the charset detection design page of Tika's documentation.
(:origin-record
 :model-id "tika-hashed-ngram"
 :developer "The Apache Software Foundation (Apache Tika)"
 :country "United States"
 :ancestry ((:model "hashed-ngram.hng" :revision "Apache Tika 4.3.0; trained 2026-11-07, seed 7"))
 :training-data "From the provenance file: Wikipedia text by language, re-encoded in each character set; Arabic, Spanish, Portuguese, Catalan and Galician Wikisource; Spanish Wikiquote; a labelled set of Common Crawl pages and files, called gold of record v1.12; and generated text and binary data. It does not say how the labels of the Common Crawl set were made. It names no model this one was trained from, and no outputs of another model. The network is small, 2.7 MB, with one hidden layer of 128, and was trained by the project outside its repository."
 :usage-policy :none
 :reviewed-by "Ouranos Claude (Windows)"
 :reviewed-on "2027-01-01")
