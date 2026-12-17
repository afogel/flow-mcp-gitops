import {
  to = google_compute_network.flow
  id = "projects/${local.project}/global/networks/flow-mcp-net"
}
import {
  to = google_compute_subnetwork.flow
  id = "projects/${local.project}/regions/${local.region}/subnetworks/flow-mcp-${local.region}"
}
import {
  to = google_compute_firewall.iap
  id = "projects/${local.project}/global/firewalls/flow-mcp-allow-iap"
}
import {
  to = google_compute_instance.flow
  id = "projects/${local.project}/zones/${local.zone}/instances/flow-mcp"
}
