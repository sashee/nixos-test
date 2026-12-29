## Backups

* runs daily, based on Restic
* configuration in the config + credentials encrypted in a directory outside the store that are loaded via systemd
* no identifiable part of the configuration (repository URL and username) should be in the Nix config
* needs to support append-only repositories (not being able to delete old snapshots is not an error)
* repository is verified after each backup (check)

### Backends and services

* there can be several backends configured for a system
* there can be several services or directories backed up

### Hardening

* minimal permissions
* can only read what it needs to, can not write anything except its own directories
* trusts the certificates from the system ca store

### Pruning

* keep-daily 7
* keep-weekly 4
* keep-monthly 12

### Snapshotting

* at the start, it creates a read-only btrfs snapshot of the subvolume that contains the directories to back up
    * if the directories span multiple subvolumes or contain mount the backup fails
    * the path is `/var/lib/restic-snapshots/<backup name>`
        * only root and the backup has access to this directory
    * if a snapshot already exists there then it is deleted first
* the backup runs on the snapshot, not the original files
* after the backup (succeeded or failed), the snapshot is deleted

#### Auto-cleanup

* at boot, all snapshots in `/var/lib/restic-snapshots` are deleted
* normal backup must not be started while it runs
