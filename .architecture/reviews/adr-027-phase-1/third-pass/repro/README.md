# Third-pass reproductions

Copied as the reviewers ran them against dc52785, so the findings can be re-run.
The specs in `untrusted/` and `semantics/` assert the *faulty* behaviour (or print
it): a fixed branch should fail them. The regression specs that pin the fixes are
in `spec/regression/adr_027_third_pass_spec.rb`.

* `untrusted/`: U1-U10. The `*_spec.rb` files run from `spec/review3/` in a checkout.
* `semantics/`: R3-B1 to R3-B3 and M1-M6; `*_bench.rb` are the performance scripts.
* `identity/`: `h.rb` with one folder per mutation probe (`s1b` to `s7`).
