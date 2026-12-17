# Mastodon@EPFL (aka social.epfl.ch)

<p align="center" width="100%">
  <img src="media/Mastodon@EPFL.png" alt="Mastodon@EPFL logo" />
  <br>This repository hold the code to deploy EPFL's Mastodon server with Ansible.
  It can be accessed at https://social.epfl.ch.
</p>


## About

Since February 2025, EPFL host its own instance of Mastodon on
https://social.epfl.ch.

[Mastodon] is an open source, self-hosted, social networking service. Mastodon
uses the [ActivityPub] protocol for federation which allows users to communicate
between independent Mastodon instances and other ActivityPub compatible
services. Mastodon has microblogging features similar to Twitter, and is
generally considered to be a part of the [Fediverse]. (Read more on [wikipedia])


## Bird's view

This repo uses [Ansible] with a wrapper that install it locally called
[Ansible suitcase]. The Mastodon blocks are deployed with Docker on the
remote hosts, following the official Docker deployment method[^1]. It results
of the deployment of 5 containers (`mastodon-web`, `mastodon-postgresql`,
`mastodon-redis`, `mastodon-sidekiq` and `mastodon-streaming`). Containers
`prometheus`, `node-exporter` and `alertmanager` ensure some basic observability
and alerting. On top of that, the `traefik` containers deals with all HTTP
requests and offers the [Let's Encrypt] TLS certificate to users.


[^1]: https://github.com/mastodon/mastodon/blob/main/docker-compose.yml


## Usage

```sh
./mastodonsible
```

By default this will deploy on the test inventory. Use `--prod` to use the
production inventory. If needed, you can use `--protect` to add a basic
authentication middlewar in the Traefik setup.

> [!NOTE]  
> To upgrade Mastodon, only change `mastodon_version` in [vars/versions.yml].
> The official Mastodon images are used as they are: the Prometheus
> instrumentation is built into Mastodon and enabled with the
> `MASTODON_PROMETHEUS_EXPORTER_*` variables, while the custom metrics
> collector [adhoc.rb] is deployed on the server by Ansible. Its metrics are
> computed every 5 minutes in the background; its header explains how to query
> them.


## Files organisation

The configuration as code will deploy everything in `/srv`:
  - `/srv/backups`
  - `/srv/mastodon`
  - `/srv/prometheus`
  - `/srv/traefik`

While folders name are self-explainatory, the storage is not always the VM's
disk. We have 2 (ceph) volumes mounted in the VM. They are using LVM. One is for
the backups, the other one for the data that may grow with time (mastodon upload
and cache). PostgreSQL, Redis and Prometheus data are on the VM's disk.

```sh
root@social-prod:~# lsblk

sda                         100G disk
└─sda1                     98.9G part /
sdb                         750G disk
└─mastodon--backup-backup   400G lvm  /srv/backups
sdc                         500G disk
└─mastodon--data-data       300G lvm  /srv/mastodon/web
```

Both volumes have free space. To extend one, without downtime:

```sh
lvextend -r -L +50G mastodon-data/data
```

> [!IMPORTANT]
> Ansible does not create these volumes, nor their `/etc/fstab` entries. Do it by
> hand on a new VM, before the first deployment. Disk names (`sdb`, `sdc`) can
> change at each reboot: use the LVM names.


## Move to another VM

Deploy on the new VM, then copy the data with [migrate-host.sh]. Its header
explains the prerequisites.



[EPFL]: https://www.epfl.ch
[mastodon]: https://joinmastodon.org
[activitypub]: https://activitypub.rocks/
[fediverse]: https://en.wikipedia.org/wiki/Fediverse
[wikipedia]: https://en.wikipedia.org/wiki/Mastodon_(social_network)

[Ansible]: https://ansible.com
[Ansible suitcase]: https://github.com/epfl-si/ansible.suitcase
[Let's Encrypt]: https://letsencrypt.org/

[vars/versions.yml]: vars/versions.yml
[migrate-host.sh]: migrate-host.sh
[adhoc.rb]: roles/mastodon/templates/adhoc.rb

<a rel="me" href="https://social.epfl.ch/@epfladmin"> </a>
<meta name="fediverse:creator" content="@epfladmin@social.epfl.ch">
