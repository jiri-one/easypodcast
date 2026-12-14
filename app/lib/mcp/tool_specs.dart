part of 'server.dart';

Tool _tool(
  String name,
  String description,
  Map<String, Schema> properties, {
  List<String> required = const [],
  bool readOnly = false,
  bool destructive = false,
}) => Tool(
  name: name,
  description: '$description $_untrusted',
  inputSchema: Schema.object(
    properties: properties,
    required: required,
    additionalProperties: false,
  ),
  annotations: ToolAnnotations(
    readOnlyHint: readOnly,
    destructiveHint: destructive,
  ),
);

final _podcastId = Schema.int(
  minimum: 1,
  description: 'Podcast ID from podcast_list or podcast_subscribe.',
);
final _episodeId = Schema.int(
  minimum: 1,
  description: 'Episode ID from episode_list or episode_search.',
);
final _changeId = Schema.int(
  minimum: 1,
  description: 'Change ID from changes_list or a write result.',
);
final _querySchema = Schema.string(
  description: 'Search text of 2–200 characters after trimming.',
);
final _limitSchema = Schema.int(
  minimum: 1,
  maximum: 200,
  description: 'Page size. Defaults to 50.',
);
final _offset = Schema.int(
  minimum: 0,
  description: 'Starting offset. Defaults to 0.',
);
final _status = Schema.list(
  items: UntitledSingleSelectEnumSchema(
    values: ['new', 'unplayed', 'inProgress', 'played', 'dismissed'],
  ),
  minItems: 1,
  description: 'Include only episodes with one of these statuses.',
);

const _cataloguePickup =
    'Open apps show the change at their next library refresh, within 15 minutes.';
const _statePickup =
    'Open apps show marks and queue changes immediately with live changes enabled.';
const _playing =
    'A device playing an episode keeps its own position and can overwrite an intervening change within about 30 seconds.';
const _downloads =
    'Devices delete downloads of dismissed episodes and of played episodes when automatic deletion is enabled.';

final _tools = [
  _tool(
    'podcast_list',
    'List podcasts by played count, then title. Use their IDs to open podcasts and list episodes.',
    {
      'includeUnsubscribed': Schema.bool(
        description: 'Also include unsubscribed podcasts that still have played, started or queued episodes. Defaults to false.',
      ),
    },
    readOnly: true,
  ),
  _tool(
    'podcast_get',
    'Read a podcast and its plain-text description.',
    {'podcastId': _podcastId},
    required: ['podcastId'],
    readOnly: true,
  ),
  _tool(
    'directory_search',
    'Find up to 25 podcasts in Apple’s directory, with Youradio Talk’s matches first when Apple has none. Pass a result’s feedUrl to podcast_subscribe.',
    {'query': _querySchema},
    required: ['query'],
    readOnly: true,
  ),
  _tool(
    'episode_list',
    'List episodes of a podcast in feed order, newest first. Use the returned episode IDs for details and changes.',
    {
      'podcastId': _podcastId,
      'status': _status,
      'limit': _limitSchema,
      'offset': _offset,
    },
    required: ['podcastId'],
    readOnly: true,
  ),
  _tool(
    'episode_search',
    'Match words in episode titles and descriptions; title matches come first. Across subscriptions, up to 100 title matches precede up to 100 description matches. Within one podcast, up to 200 results.',
    {'query': _querySchema, 'podcastId': _podcastId, 'status': _status},
    required: ['query'],
    readOnly: true,
  ),
  _tool(
    'episode_get',
    'Read an episode, including its enclosure URL and plain-text description.',
    {'episodeId': _episodeId},
    required: ['episodeId'],
    readOnly: true,
  ),
  _tool(
    'queue_get',
    'Read the listening queue in order. Pass updatedAt to queue_set when replacing it.',
    {},
    readOnly: true,
  ),
  _tool(
    'in_progress_list',
    'List unfinished episodes started at least 10 seconds in, most recent change first.',
    {'limit': _limitSchema},
    readOnly: true,
  ),
  _tool(
    'new_episodes_list',
    'List new episodes from the last 30 days in subscriptions shown in New episodes, newest first.',
    {'limit': _limitSchema, 'offset': _offset},
    readOnly: true,
  ),
  _tool(
    'changes_list',
    'List recent changes, newest first. Use a changeId with change_undo.',
    {
      'limit': Schema.int(
        minimum: 1,
        maximum: 500,
        description: 'Number of entries. Defaults to 50.',
      ),
    },
    readOnly: true,
  ),
  _tool(
    'podcast_subscribe',
    'Subscribe using a feed URL. Use directory_search to find a feed or a feedUrl from podcast_list to resubscribe. $_cataloguePickup',
    {
      'feedUrl': Schema.string(
        minLength: 1,
        description: 'HTTP or HTTPS feed URL.',
      ),
    },
    required: ['feedUrl'],
  ),
  _tool(
    'podcast_unsubscribe',
    'Stop following and refreshing a podcast. The episodes and listening history are kept. $_cataloguePickup',
    {'podcastId': _podcastId},
    required: ['podcastId'],
    destructive: true,
  ),
  _tool(
    'podcast_update',
    'Set whether a podcast appears in New episodes on all devices. $_cataloguePickup',
    {'podcastId': _podcastId, 'showInNewEpisodes': Schema.bool()},
    required: ['podcastId', 'showInNewEpisodes'],
  ),
  _tool(
    'podcast_change_feed',
    'Replace a subscribed podcast’s feed URL, for example when the publisher moves the feed or issues a new private link. '
        'The server fetches the new feed and matches its episodes like a refresh, so episode IDs, listening history and the queue stay. '
        'It refuses a feed that belongs to another podcast or, when the podcast already has episodes, shares none of them. $_cataloguePickup',
    {
      'podcastId': _podcastId,
      'feedUrl': Schema.string(
        minLength: 1,
        description: 'New HTTP or HTTPS feed URL.',
      ),
    },
    required: ['podcastId', 'feedUrl'],
    destructive: true,
  ),
  _tool(
    'podcast_refresh',
    'Refresh one subscribed feed and read its result, or start a pass over all subscriptions and return progress immediately. '
        'Calling again without an ID joins a running pass. Afterwards podcast_list shows each feed’s lastSuccessAt and lastError.',
    {'podcastId': _podcastId},
  ),
  _tool(
    'episode_update',
    'Mark episodes played, unplayed or dismissed and reset their positions. Played episodes cannot be dismissed. '
        'Use andOlder with status dismissed and one episode ID from episode_list to dismiss it and older episodes that haven’t been started or queued. '
        'Dismissal keeps played counts and podcast order. If more than 5000 would change, dismiss from an older episode first. '
        '$_downloads $_playing $_statePickup',
    {
      'episodeIds': Schema.list(
        items: _episodeId,
        minItems: 1,
        maxItems: 500,
        uniqueItems: true,
      ),
      'status': UntitledSingleSelectEnumSchema(
        values: ['played', 'unplayed', 'dismissed'],
      ),
      'andOlder': Schema.bool(
        description:
            'Dismiss this and older eligible episodes in the same podcast.',
      ),
    },
    required: ['episodeIds', 'status'],
    destructive: true,
  ),
  _tool(
    'queue_set',
    'Replace the whole queue with the supplied IDs in order. Read queue_get first. '
        'Adding a played or dismissed episode resets its status and position. A finished episode still in the stored queue is dropped. '
        'Mark it unplayed with episode_update before queueing it again. $_playing $_statePickup',
    {
      'episodeIds': Schema.list(
        items: _episodeId,
        maxItems: 1000,
        uniqueItems: true,
        description: 'Complete new queue in order.',
      ),
      'expectedUpdatedAt': Schema.combined(
        description:
            'The updatedAt from queue_get, including null for no queue.',
        anyOf: [Schema.string(), Schema.nil()],
      ),
    },
    required: ['episodeIds', 'expectedUpdatedAt'],
    destructive: true,
  ),
  _tool(
    'change_undo',
    'Reverse a recorded change if its affected values still match. The undo is recorded and can also be undone. '
        '$_downloads $_playing $_statePickup $_cataloguePickup',
    {'changeId': _changeId},
    required: ['changeId'],
    destructive: true,
  ),
];
