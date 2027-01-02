;;; The models in deploy/tika's image, each with its reviewed origin record (#1668). The licence
;;; check reads this list (scripts/check-licences.lisp --image-models). The image's build fails when a
;;; model file in it is not listed here by checksum, or a listed one is missing.
(:image-models
 (:model :model-id "tesseract-eng"
         :file "eng.traineddata"
         :sha256 "7d4322bd2a7749724879683fc3912cb542f19906c83bcc1a52132556427170b2"
         :licence "Apache-2.0"
         :source "https://github.com/tesseract-ocr/tessdata_fast, tag 4.1.0"
         :origin-record "models/eng.sexp")
 (:model :model-id "tesseract-osd"
         :file "osd.traineddata"
         :sha256 "9cf5d576fcc47564f11265841e5ca839001e7e6f38ff7f7aacf46d15a96b00ff"
         :licence "Apache-2.0"
         :source "https://github.com/tesseract-ocr/tessdata_fast, tag 4.1.0"
         :origin-record "models/osd.sexp")
 (:model :model-id "tika-hashed-ngram"
         :file "org/apache/tika/ml/chardetect/hashed-ngram.hng, in tika-encoding-detector-mojibuster-4.3.0.jar"
         :sha256 "b1a64c01b6404c1dbe9644a054907e4975e9cb527b12c31895612806f72ebeb4"
         :licence "Apache-2.0"
         :source "https://github.com/apache/tika, tag 4.3.0"
         :origin-record "models/hashed-ngram.sexp"))
