Role Name
=========

Installs and configures [Gitlab CE](https://about.gitlab.com/install/#ubuntu)
Requirements
------------

Role Variables
--------------

```bash
gitlab_version: ""  # e.g. "19.6.1-ce.0"; empty installs the latest gitlab-ce
gitlab_locale: "en_US.UTF-8"  # must be UTF-8; omnibus initdb uses -E UTF8
gitlab_trusted_proxies: "'172.20.80.13', '172.20.80.14', '172.20.80.19'"
gitlab_loadbalancer_domain_name: "gitlab-{{ environment }}.lib.princeton.edu"
```

BSD

An optional section for the role authors to include contact information, or a website (HTML is not allowed).
