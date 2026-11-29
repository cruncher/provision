Quick and dirty provisioning script, will install the following on a bare Debian Trixie:

* nginx
* supervisor (with rc.d init scripts)
* PostrgreSQL and PostGIS
* Imaging libraries for PIL
* Redis, Memcached


Usage (as root, on a fresh image):

    curl -fsSL https://raw.githubusercontent.com/cruncher/provision/trixie/provision.sh | bash

Answer the prompts, or set `YN_SOURCES=y`, `YN_SWAP=y` and `SWAP_GB=<size>` to run
unattended. The run aborts on the first failed step; progress goes to `/var/log/provision.log`.

