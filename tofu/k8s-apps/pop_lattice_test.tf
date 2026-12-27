# The pg_lattice 0.2.0 test on a restored copy of Pop's data passed. Its Jobs remove themselves an hour
# after they end, so they are only let go of here: left in place, every apply would run them again.
removed {
  from = kubectl_manifest.pop_lattice_test
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubectl_manifest.pop_lattice_test_2
  lifecycle {
    destroy = false
  }
}
