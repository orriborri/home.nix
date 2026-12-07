{ pkgs }:
{
  pinnedRepo = pkgs.writeShellApplication {
    name = "kirocrew-pinned-repo";
    runtimeInputs = [ pkgs.git ];
    text = ''
      exec ${pkgs.python3}/bin/python3 ${./scripts/kirocrew_pinned_repo.py} "$@"
    '';
  };
}
