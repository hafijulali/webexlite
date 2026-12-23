/// Revocable credential owned first by an OAuth attempt, then by its API session.
final class AppLoginSecret {
  AppLoginSecret(this.value);

  String? value;

  void clear() => value = null;
}
