# Features for the host anya-feher-laptop

## Information

* hostname: `anya-feher-laptop`

## Installation

* [](./features/installation.md)

## System

* [](./features/system/system.md)
* 2 users
    * anya: no sudo, has password, auto-logged in, can manage wifi
    * sashee: sudo, can only ssh in (key only, public key provisioned in config), no password or console login
* graphical
* never suspend
* lid close or inactivity locks
* system and keyboard language is Hungarian
* LUKS with boot password to unlock the encrypted main drive
    * all drives are opened with discard allowed
        * why? => fstrim otherwise can't work
* bluetooth disabled
* keyboard layout: Hungarian default, easy switch to Colemak

## Partitions

* [](./features/partitions/main.md)

## Wifi

* [](./features/wifi.md)

## DNS-over-HTTPS

* [](./features/doh.md)

## Auto upgrade

* [](./features/auto-upgrade.md)
* do not reboot automatically, takes effect on next manual reboot

## Auto GC

* [](./features/gc.md)
* generations are kept for 14 days

## Monitoring

* [](./features/monitoring.md)
* runs daily
* tolerates being off for up to 14 days

## Backups

* PROVISIONAL: will be added later

## Dotfiles

* [](./features/dotfiles.md)

## Iroh SSH

* [](./features/iroh-ssh.md)

## Firewall

* [](./features/firewall.md)
