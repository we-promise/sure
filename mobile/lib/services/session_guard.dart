/// Invalidates asynchronous work that belongs to an earlier authenticated
/// session. Operations capture [current] before awaiting and verify it again
/// immediately before mutating provider state or persistent storage.
class SessionGuard {
  int _generation = 0;

  int get current => _generation;

  bool isCurrent(int generation) => generation == _generation;

  void invalidate() {
    _generation++;
  }
}
