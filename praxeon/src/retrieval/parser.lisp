;;;; retrieval/parser.lisp --- the document parser protocol (#1457).
;;;;
;;;; A document parser turns a file's bytes into text a corpus can sync: one string, with the
;;;; document's headings written as Markdown heading lines, so a chunker that splits at headings
;;;; can see them. Apache Tika server is the first backend (praxeon/tika); Docling can be a
;;;; second, behind the same generic function.

(in-package #:praxeon/retrieval/corpus)

(defstruct (parsed-document (:constructor make-parsed-document (&key text metadata)))
  "What a DOCUMENT-PARSER made of a file. TEXT is the document's text, each heading on a line
of its own as a Markdown heading (# to ######), and paragraphs separated by blank lines.
METADATA is a hash table, keyed by the parser's own names (Tika's are, for example,
\"Content-Type\" and \"dc:title\"), of strings or vectors of strings."
  text metadata)

(defclass document-parser () ()
  (:documentation "Something that turns a file's bytes into a PARSED-DOCUMENT, through
PARSE-DOCUMENT."))

(defgeneric parse-document (parser content &key content-type name)
  (:documentation "CONTENT, a file's bytes as an octet vector or a pathname to read them from,
as a PARSED-DOCUMENT. CONTENT-TYPE is the file's media type when the caller knows it, and NAME
its file name, which a parser may use to tell the type; either may be NIL."))
