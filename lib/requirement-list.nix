# Parses a checked-requirements list (spec/features/rpi/required-*.txt) into its entries:
# one per non-empty line, each the list of that line's whitespace-separated fields. `#`
# starts a comment that runs to the end of the line.
#
# Read at evaluation time, so the checks built from it are plain data in, generated shell
# out -- and a malformed line is an evaluation error that names the file, not a build log
# to dig through.
{ lib }:
let
  fields = line:
    builtins.filter (f: builtins.isString f && f != "")
      (builtins.split "[[:space:]]+" (builtins.head (lib.splitString "#" line)));
in
file:
builtins.filter (entry: entry != [ ])
  (map fields (lib.splitString "\n" (builtins.readFile file)))
