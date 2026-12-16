# Neural Light Studio architecture and roadmap

See the [0.2 plan](Version-0.2.md) for proposed features, migration and acceptance tests.

The document window and `neural-light` share StudioKit. The front end owns selection, camera and playback. The kit owns project decoding, the processing pipeline, preview geometry and export. The game-facing reader lives in `Runtime`. The app does not need a game checkout.

A `.nlightproject` project is a versioned JSON document with the tool identifier, a name, numerical controls and optional embedded input. Imports may contain private data. Inspect a project before sharing it. `.nlight` is the runtime export. The [engine guide](Engine.md) covers the format and supported inputs.

## Validation and development priorities

These are targets for continued development. A passing demo covers only the included fixture.

1. Expand the [held-out pose checks](GeometryStates.md#inspect-a-pose) to production scenes with more than three overlapping groups.
2. Compare full-precision traces at several ray budgets with the current blocked-path measurements.
3. Profile streaming and decode cost on large scenes.
