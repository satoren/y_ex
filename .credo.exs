# Merged into credo's default configuration.
#
# lib/pure is a port of yrs. Its functions follow the Rust ones branch by branch, so that
# the two can be compared, and the hot loops keep their state in arguments: held in a
# tuple or record instead, it is copied for every value (measured slower for the v2
# encoder). The three checks on the size of a function are off there and in the tests;
# all other checks apply everywhere.
size_checks = [files: %{excluded: ["lib/pure/", "test/"]}]

%{
  configs: [
    %{
      name: "default",
      checks: %{
        extra: [
          {Credo.Check.Refactor.CyclomaticComplexity, size_checks},
          {Credo.Check.Refactor.FunctionArity, size_checks},
          {Credo.Check.Refactor.Nesting, size_checks}
        ]
      }
    }
  ]
}
