{
  python3,
  writeShellScriptBin,
}:
writeShellScriptBin "dmarc-collect" ''
  exec ${python3}/bin/python3 -I ${./collect.py} "$@"
''
