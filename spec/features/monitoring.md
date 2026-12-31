## Monitoring

### Healthcheck monitoring

* reports success:
    * backups ran successfully in the last 14 days
    * disk is alright
        * the last btrfs scrub found no uncorrectable errors
    * auto-upgrade run successfully in the last 14 days
    * gc ran successfully in the last 14 days
    * number of generations is not too big
    * iroh-ssh is working and port 22 is closed, and it did not fall back since the last monitoring run
    * [boot partition is valid](./system/checking-boot-partition.md)
* plus a couple of infos: disk usage, last boot time, kernel version, common repo rev + last updated + url
* remote url is configured outside the store, it is an encrypted credential that is loaded by the systemd unit
* uses the healthchecks API

