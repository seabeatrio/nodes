import 'dart:io';

import 'package:blind_server/db.dart';
import 'package:dart_frog/dart_frog.dart';

/// Blind-relay sync endpoint for one user (agents.md §4.1).
///
/// ════════════════════════════════════════════════════════════════════
/// BLIND ON PURPOSE. This server is a post office, not a reader:
///
///   - It stores whatever base64 string the client sends, VERBATIM.
///   - It never parses, decrypts, validates or indexes blob CONTENT.
///   - It has NO business logic: no merging, no ordering of blocks, no
///     understanding of CRDTs — only (user_id, timestamp) routing.
///   - If the database were leaked, an attacker would learn only HOW
///     MANY blobs each user stored and WHEN — nothing else.
///
/// The only structure this endpoint touches is the envelope
/// (`timestamp` int + non-empty `blob` string), the way a mail clerk
/// checks an envelope has an address — never the letter inside.
/// ════════════════════════════════════════════════════════════════════
///
/// POST /sync/<user_id>
///     Authorization: Bearer <token>
///     Body: {"timestamp": 1690000000, "blob": "base64_string_here"}
///     → 200 {"status": "received"}   (400 on a malformed envelope)
///
/// GET /sync/<user_id>?since=<timestamp>
///     Authorization: Bearer <token>
///     → 200 [{"timestamp": ..., "blob": "..."}, ...]  (ASC by timestamp,
///       strictly newer than `since`; missing `since` = 0 = everything;
///       no records → [])
///
/// AUTH (MVP placeholder): one static dev token, overridable via the
/// BLIND_RELAY_TOKEN environment variable. This is a door lock, not an
/// identity system — real auth arrives with the first real deployment.
const String _kDevToken = 'dev-token';

/// Entry point for both methods of /sync/<user_id>.
///
/// SIGNATURE NOTE (dart_frog 1.2.x): for a dynamic route file like
/// `[user_id].dart`, the code generator wires the path segment as an
/// EXTRA POSITIONAL argument (it emits `onRequest(context, user_id)`),
/// matching shelf_router's convention. A single-argument handler fails
/// to compile — the generated server.dart calls this with two arguments.
Future<Response> onRequest(RequestContext context, String userId) async {
  if (!_isAuthorized(context.request)) {
    return Response.json(
      statusCode: HttpStatus.unauthorized,
      body: <String, Object?>{'error': 'unauthorized'},
    );
  }

  // `userId` is the <user_id> segment itself: present and non-empty
  // whenever this handler runs (the router only matches concrete
  // segments for <user_id>).
  switch (context.request.method) {
    case HttpMethod.post:
      return _handlePost(context, userId);
    case HttpMethod.get:
      return _handleGet(context, userId);
    // The blind relay speaks exactly two verbs. Everything else —
    // including PUT/DELETE — is refused: stored blobs are immutable.
    case HttpMethod.delete:
    case HttpMethod.head:
    case HttpMethod.options:
    case HttpMethod.patch:
    case HttpMethod.put:
      return Response.json(
        statusCode: HttpStatus.methodNotAllowed,
        body: <String, Object?>{'error': 'method not allowed'},
      );
  }
}

/// MVP auth: `Authorization: Bearer <token>` must carry the expected
/// token (env BLIND_RELAY_TOKEN, default [_kDevToken]). No sessions, no
/// hashing, no user database — the relay stays dumb.
bool _isAuthorized(Request request) {
  final header = request.headers['authorization'] ?? '';
  const scheme = 'Bearer ';
  if (!header.startsWith(scheme)) return false;
  final token = header.substring(scheme.length).trim();
  if (token.isEmpty) return false;
  final expected =
      Platform.environment['BLIND_RELAY_TOKEN'] ?? _kDevToken;
  return token == expected;
}

/// Validates the ENVELOPE only, then stores the blob verbatim.
Future<Response> _handlePost(RequestContext context, String userId) async {
  final Object? body;
  try {
    body = await context.request.json();
  } on Object catch (_) {
    return Response.json(
      statusCode: HttpStatus.badRequest,
      body: <String, Object?>{'error': 'invalid JSON body'},
    );
  }
  if (body is! Map) {
    return Response.json(
      statusCode: HttpStatus.badRequest,
      body: <String, Object?>{'error': 'body must be a JSON object'},
    );
  }

  final timestamp = body['timestamp'];
  final blob = body['blob'];
  if (timestamp is! int) {
    return Response.json(
      statusCode: HttpStatus.badRequest,
      body: <String, Object?>{'error': '"timestamp" must be an integer'},
    );
  }
  // NOTE: deliberately NOT a base64 check. The relay is blind — any
  // non-empty string is a valid blob as far as the server is concerned.
  if (blob is! String || blob.isEmpty) {
    return Response.json(
      statusCode: HttpStatus.badRequest,
      body: <String, Object?>{'error': '"blob" must be a non-empty string'},
    );
  }

  insertRecord(database, userId: userId, timestamp: timestamp, blob: blob);
  return Response.json(body: <String, Object?>{'status': 'received'});
}

/// Hands back every stored blob for this user that is newer than the
/// `since` cursor, oldest first. The content is returned exactly as it
/// was stored — merge/decrypt is the RECEIVING CLIENT's job.
Response _handleGet(RequestContext context, String userId) {
  final rawSince = context.request.uri.queryParameters['since'];
  final int since;
  if (rawSince == null) {
    since = 0; // no cursor → the whole history for this user
  } else {
    final parsed = int.tryParse(rawSince);
    if (parsed == null) {
      return Response.json(
        statusCode: HttpStatus.badRequest,
        body: <String, Object?>{'error': '"since" must be an integer'},
      );
    }
    since = parsed;
  }

  final records = recordsSince(database, userId: userId, since: since);
  // An empty result is still a success: "nothing new since <cursor>".
  return Response.json(body: records);
}
