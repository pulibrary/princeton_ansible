# Figgy Infrastructure

[Figgy](https://pulibrary.github.io/dls-handbook/applications.html#figgy) has a number of system dependencies. Before we migrate Figgy in its entirety to Nomad, this deploys those dependencies in Nomad and makes them available to our VM apps.

## Deployment

`ansible-playbook playbooks/nomad_figgy_infrastructure.yml -e runtime_env=[staging/production]`

### RabbitMQ

This deploys a cluster of three RabbitMQ nodes that replicates all data and fails over, to allow for any single node to be deleted.

Very carefully control which nodes this deploys on by updating the HCL.

- **Rebuilding a node**: Rebuild it, run the `nomad` playbook, then `nomad system gc`.
- **Adding a node**: Add it to `rabbitmq_hosts` and run this playbook.
- **Removing a node**: Just don't. If you must, bring it down, remove it from the HCL, exec into one of the allocations from the UI and run `rabbitmqctl forget_cluster_node rabbit@<hostname>.lib.princeton.edu`, then deploy the HCL.

The admin interfaces are available here:

**Staging**: https://figgy-rabbitmq-staging.lib.princeton.edu
**Production**: https://figgy-rabbitmq-production.lib.princeton.edu

#### Wiping the Cluster

If you need to fully reset the cluster do the following:

1. Stop the job
1. `ssh deploy@nomad-host-prod1.lib.princeton.edu`
1. `nomad volume status -type host | grep rabbitmq-staging-cluster`
1. For each volume: `nomad volume delete -type host <volume-id>`
1. Run the playbook (to recreate volumes and deploy / start jobs)

### Memcached

This deploys a single memcached instance
