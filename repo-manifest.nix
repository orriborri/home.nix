{
  lib,
  file ? ./config/repos.toml,
}:

# The repo manifest (config/repos.toml) with its defaults applied. The one
# place that knows the field defaults, the role filter and the checkout
# layout; every consumer goes through it instead of reading the TOML.
let
  withDefaults =
    repo:
    {
      targets = [
        "workstation"
        "headless"
      ];
      shallow = true;
      graph = true;
    }
    // repo;
in
rec {
  repos = map withDefaults (builtins.fromTOML (builtins.readFile file)).repos;

  # Repos the given role ("workstation" or "headless") checks out.
  reposFor = role: builtins.filter (repo: builtins.elem role repo.targets) repos;

  # Checkout directory under a shared code root: code/<x> -> <baseDir>/<x>.
  destinationFor = baseDir: repo: "${baseDir}/${lib.removePrefix "code/" repo.path}";
}
