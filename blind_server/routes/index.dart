import 'package:dart_frog/dart_frog.dart';

/// Liveness probe. Serves NO data and touches NO storage: the blind
/// relay exposes exactly one resource — the `/sync/<user_id>` endpoint
/// (the file `routes/sync` + `[user_id].dart`). Everything else is
/// intentionally absent: less surface, less to trust.
Response onRequest(RequestContext context) {
  return Response(body: 'Blind relay is up. It cannot read your data.');
}
