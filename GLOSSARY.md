# Glossary

**Repo manifest**: the list of git repositories every host checks out,
declared in `config/repos.toml` and read only through `repo-manifest.nix`,
which applies the field defaults (`targets`, `shallow`, `graph`).

**Role**: what kind of host a configuration is for, `workstation` (the
laptop) or `headless` (the EC2 box). Set as `kirocrew.role`; a repo's
`targets` lists the roles that check it out.
