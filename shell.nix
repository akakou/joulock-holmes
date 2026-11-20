{ pkgs ? import <nixpkgs> {} }:
pkgs.mkShell {
  packages = with pkgs; [ xonsh openssh rsync android-tools perfetto.tools git ];
  shellHook = ''
    export PYTHONPATH="${toString ./.}:''${PYTHONPATH:-}"
  '';
}
