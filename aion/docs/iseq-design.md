# The CL sequence protocol: design (#19)

This note covers the design step of #19 and nothing more. It states the operations, how they
dispatch, and what CL users' collections are built on. The choices are backed by a prototype
that was measured in both Coalton compilation modes. Implementation follows in separate pull
requests, after this design is reviewed.

The prototype is in [`iseq/`](iseq/): `core.lisp` (Coalton), `face.lisp` (CL) and
`measure.lisp`. It is not a shipped system. To repeat the measurements:

```sh
sbcl --dynamic-space-size 4096 --script scripts/with-mode.lisp dev     aion/docs/iseq/measure.lisp
sbcl --dynamic-space-size 4096 --script scripts/with-mode.lisp release aion/docs/iseq/measure.lisp
```

The figures below come from one run of each, with 5,000,000 iterations per timing, the median of
three. They were taken on Linux x86-64 under WSL, with SBCL 2.6.10 and Coalton at a07305a5, on
the tree at eaf231ea. They compare options on one machine; they are not a benchmark of Aion.

## What #19 asks for

A CL user who never writes Coalton gets immutable collections, a persistent vector and a
persistent hash map, built on Coalton's `Seq` (an RRB vector) and `HashMap` (a HAMT). The same
small set of operations works on those and on CL lists and vectors: `first`, `rest`, `cons`,
`conj`, `seq`, `into`, `count` and `get`.

## The decisions

### 1. The operations are CLOS generic functions, not a protocol macro

The prototype defined `count`, `nth` and `conj` three ways:
- **CLOS generic functions** (`defgeneric`, with a method per type);
- **one function per operation using `etypecase`**, over a fixed set of types;
- **a Clojure-style `define-protocol` macro**.

The macro expands to `defgeneric`, so it dispatches exactly as the generic functions do. All it
adds is a name for the group of functions and a `satisfies-p` test. In release mode the cost of
one call was:

| `count` on a 32-item Seq | release | development |
|---|---|---|
| calling the Coalton function directly | 4.8 ns | 20.0 ns |
| generic function on Aion's wrapper | 8.0 ns | 24.0 ns |
| the protocol macro (the same generic function) | 7.2 ns | 23.2 ns |
| `etypecase` on Aion's wrapper | 5.6 ns | 20.8 ns |

| `count`, cycling through a list, a vector and a wrapper | release | development |
|---|---|---|
| generic function | 14.4 ns | 26.4 ns |
| `etypecase` | 11.2 ns | 17.6 ns |

| `nth 17` on a 32-item Seq | release | development |
|---|---|---|
| calling the Coalton function directly | 8.0 ns | 16.8 ns |
| generic function on Aion's wrapper | 11.2 ns | 20.0 ns |
| `etypecase` on Aion's wrapper | 8.8 ns | 19.2 ns |

In release mode, a generic function cost 2.4 to 3.2 ns per call more than `etypecase`. The
protocol macro's 7.2 ns against the generic function's 8.0 ns for `count` is the same code
measured twice, so differences of a nanosecond are within this measurement's noise. In exchange, a user can add
methods for a collection type of their own, which is the reason to have a protocol at all.
`etypecase` would make the set of collection types fixed when Aion is compiled. The macro adds
machinery and no dispatch difference. `satisfies-p` can be a plain function over the generic
functions' methods if it is ever wanted, as it is in the prototype.

This is the lean already recorded in [`aion-vision.md`](aion-vision.md) §2, now measured.

### 2. Aion wraps Coalton's values in structures of its own, and dispatches on those

Coalton's `Seq` and `HashMap` values are CL classes in both modes. Measured:

| value | class, development | class, release |
|---|---|---|
| empty `Seq`, and with 3 items | `coalton/seq::seq/leafarray` | the same |
| `Seq` with 100 items | `coalton/seq::seq/relaxednode` | the same |
| `HashMap` | `coalton/hashmap::hashmap/hashmap` | the same |

`(typep x 'coalton/seq:seq)` is true in both modes, and a method specialised on that class
works. Aion still does not specialise on it. Coalton promises no representation for a
`define-type`, so dispatching on its class is the dependency that
[`docs/coalton-patterns.md`](../../docs/coalton-patterns.md) §7 forbids. A Coalton release
could change the class without breaking anything Coalton promises, and every CL user's code
would break at once.

So each collection is one of Aion's own structures, holding the Coalton value in a read-only
slot. The prototype calls them `pvec` and `pmap`. The wrapper itself costs under 1 ns per call:
in release mode, `etypecase` on the wrapper took 0.8 ns more than calling Coalton directly, for
both `count` and `nth`. A generic function specialised on Coalton's own class took 6.4 ns for
`count`, against 8.0 ns on the wrapper. Each new collection also allocates 16 more bytes:

| `conj` onto a 32-item Seq | release | development |
|---|---|---|
| calling the Coalton function directly | 52.8 ns, 352 bytes | 100.8 ns, 400 bytes |
| generic function on Aion's wrapper | 56.8 ns, 368 bytes | 107.2 ns, 416 bytes |
| `etypecase` on Aion's wrapper | 56.0 ns, 368 bytes | 104.0 ns, 416 bytes |

### 3. Aion's collections are not CL sequences

SBCL's extensible sequences would let `cl:length`, `cl:elt` and the rest of CL's sequence
functions accept a persistent vector. The prototype measured a class built that way (`pseq`)
and does not recommend it, for three reasons:
- **The class has to be a `defclass` that inherits `standard-object`.** That makes it a second
  wrapper, beside the `defstruct` one, and slower: `cl:length` took 9.6 ns where the generic
  function took 8.0, and `cl:elt` 13.6 ns where the generic function took 11.2 (release).
- **CL's sequence functions need more than reading.** With only `length` and `elt` defined,
  `cl:reverse` signals `sb-sequence:protocol-unimplemented` for `make-sequence-like`. Making
  them all work means defining the construction protocol.
- **Several CL sequence functions change their argument.** `sort`, `fill`, `replace`,
  `nreverse` and `(setf elt)` would have to either signal on an immutable collection or copy
  it. Both surprise a CL user, who expects these to work in place.

A CL user who needs a CL sequence converts with `into`, for example `(into '() v)` for a list.

### 4. `rest` of a persistent vector is a view, not a new vector

Coalton's `Seq` has no cheap way to drop its first item: `seq:drop` and `pop-front` rebuild part
of the tree. The prototype walked a 1000-item vector through generic `first` and `rest`
functions, as code using the protocol would. The two walks differ only in what `rest` returns:
a new wrapped vector without the first item, or a view, which is a small structure holding the
same Seq and the next offset.

| per walk of 1000 items | release | development |
|---|---|---|
| `rest` returns a new vector (`seq:drop 1`) | 1.73 ms, 3.7 MB | 3.21 ms, 3.9 MB |
| `rest` returns a view | 39 µs, 96 KB | 110 µs, 80 KB |

The view's figures include allocating one view per step and dispatching both generic functions.
So `rest` of a persistent vector returns a view. Clojure does the same for a vector's `seq`. The
view is a third structure, with methods for the same operations.

### 5. Elements and keys are any CL object, compared with `equal`

A CL user puts any CL object into a collection. The prototype's Coalton type for that is
`LispObject`, whose representation is `cl:t`. Its `Eq` instance is `cl:equal` and its `Hash`
instance is `cl:sxhash`; those two agree as `Hash` requires. Everything a CL caller uses is a
monomorphic function in `LispObject`, because a function with a `Hash` constraint cannot be
called from CL (patterns §5).

Measured: a string key is found by a different string with the same characters, and a list key
by an `equal` list.

What `equal` means for users, which the documentation will have to say:
- Strings compare by content and case.
- Lists compare by structure.
- Two structure or CLOS instances are the same key only when they are the same object.
- Two vectors other than strings and bit vectors are the same key only when they are the same
  object.

Letting users give their own types an equality is [`aion-vision.md`](aion-vision.md) §4, and it
stays open. It does not block the vector and map.

### 6. No `Optional` crosses into CL

A lookup takes the default to return when nothing is found: `(get m k default)`, as `cl:gethash`
does. Coalton's `None` is true in CL (patterns §5z), and an `Optional` argument is not checked
when it crosses (§5y), so none crosses in either direction. The prototype checks that a missing
key gives the default, and that `nil` stored as an element comes back as `nil`, not as "missing".

## The operations

| operation | list | CL vector | persistent vector | persistent map |
|---|---|---|---|---|
| `(count c)` | its length | its length | its size | the number of entries |
| `(get c k &optional default)` | `default` | the item at index `k` | the item at index `k` | the value for key `k` |
| `(first c)` | `car` | item 0 | item 0 | the first entry as `(key . value)` |
| `(rest c)` | `cdr` | a view from index 1 | a view from index 1 | a view of the remaining entries |
| `(seq c)` | itself, `nil` when empty | a view, `nil` when empty | a view, `nil` when empty | a view of the entries, `nil` when empty |
| `(cons x c)` | `cl:cons` | an Aion cons cell: `first` is `x`, `rest` is `(seq c)` | the same | the same |
| `(conj c x)` | `x` added at the front | a new CL vector with `x` at the end, a copy, so linear in its length; `c` is unchanged | a new vector with `x` at the end | `x` is `(key . value)`; a new map |
| `(into to from)` | `conj` of each item of `from` onto `to` | the same | the same | the same |

`cons` returns a CL cons only for a list, so that the result is still a proper list there; on
anything else it returns Aion's own cell, because a CL cons whose `cdr` is a view would be an
improper list to every CL function.

For a list, `get` returns `default`, as Clojure's `get` returns `nil` on a list, because finding
an item by index in a list is linear. `nth` is the indexed operation for every ordered
collection.

These names are CL symbols: `first`, `rest`, `cons`, `count` and `get`. The package that exports
them shadows CL's, and a user reaches them through a local nickname, for example
`(:local-nicknames (#:s #:aion/seq))` and `(s:first v)`. Whether to have a convenience package
that re-exports this surface is [`aion-vision.md`](aion-vision.md) §7, and it stays open.

## What is not decided here

- Persistent sets (#20) and their equality (vision §4 for user types).
- Lazy sequences (#23). This design's `seq` and `rest` return views, not lazy sequences.
- Whether CL users ever see a Coalton type (vision §3). This design shows them none: every value
  that crosses is a CL value or one of Aion's structures.
- The package names `aion/seq` and `aion/cl`. This note uses `aion/seq` for the protocol.

## Next steps

The implementation is three pull requests, each reviewed after this note:
1. The Coalton layer: `LispObject` and the monomorphic functions, with tests in both modes.
2. The CL face: the structures, the generic functions and the views, with tests that compare
   each operation on a persistent collection against the same operation on a CL list or vector.
3. The documentation: what `equal` means for keys, and how to convert to and from CL sequences.
