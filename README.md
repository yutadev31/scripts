# Personal Scripts

A collection of personal scripts for setting up and maintaining my machines.

The repository is intentionally small for now and will grow as new scripts are
added.

## Included scripts

- [`installer/install-arch.sh`](installer/install-arch.sh) — Arch Linux installer.
- [`installer/install-ubuntu.sh`](installer/install-ubuntu.sh) — Ubuntu installer.

## Notes

These scripts are tailored to my own setup. Review and adapt them for your
hardware, network, user name, and security requirements before use.

### Installer configuration

Before running either installer, create a local configuration file and edit
the time zone, console keymap, locale (`LANG`), login name, full name, and DNS
servers:

```sh
cp installer/config.example.sh installer/config.sh
```

`installer/config.sh` is ignored by Git so machine-specific settings are not
committed accidentally.

## License

This project is licensed under the MIT License.
