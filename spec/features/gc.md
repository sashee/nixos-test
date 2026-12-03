## Auto GC

* after boot it deletes old generations and runs gc
* plus there is a weekly gc
* it does not run if the nixos-upgrade script is running
* after the gc, run fstrim as part of the same run
    * same config as the normal fstrim
        * except that it uses minimum=1M
            * why? => trimming small gaps is slow
    * an fstrim failure does not fail the gc

### Nix build directories

* nix build directories are cleaned up automatically

