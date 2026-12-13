# CPU reference and hinged-door study

The native CPU tracer checks indirect lighting independently of the Metal sampler. It shares the normalized geometry, receiver positions, global row IDs and light convention. Its own double-precision tree and triangle tests trace every primary and shadow ray. NLGT v1 and v2 stay unchanged.

## Use the reference

Open [Sample.nlightproject](../Examples/Sample.nlightproject). In **Sample** or **Compare**, choose **CPU** under **Reference tracer**. The sample view shows the first lamp's red-channel coverage. In Compare, select **Reference** on one side and **Neural field** on the other. The error image and every held-out and boundary metric use the selected reference. The table times evaluation only. The CPU tracer runs before that timer starts.

This is a per-window setting. Metal remains the default. Training and field export keep using the original Metal samples. Export's comparison report also uses Metal. The CPU-only CLI operations below work without creating a Metal device.

```sh
swift build -c release -j 3
cli="$(swift build -c release --show-bin-path)/neural-light"
project=Examples/Sample.nlightproject
mkdir -p build/reference
"$cli" sample "$project" --cpu --out build/reference/cpu.f32
"$cli" cpu-report "$project" > build/reference/cpu.json
"$cli" door-study "$project" > build/reference/door.json
```

For a comparison with the Metal sampler and a trained neural field, use a Metal-capable Mac.

```sh
"$cli" cpu-report "$project" --compare-metal > build/reference/compare.json
```

`sample --cpu` writes every row in the [existing Float32 layout](Engine.md). `Engine.cpuSamples(project, heldOutOnly: true)` returns the validation rows in original order. Both contain unweighted RGB per lamp. `cpu-report` samples rows with index modulo seven equal to three, applies current gains and returns the mean linear RGB, lit count and elapsed CPU tracing time. A point is counted as lit if its squared RGB length exceeds 10⁻¹².

## What the check measures

The [C++ reference](../Sources/Baker/Reference.cpp) builds a separate median tree over triangle centroids and tests supporting planes with precomputed dual-basis coordinates. The [Metal sampler](../Sources/Kit/Sampling.swift) uses escape indices and a ray/triangle determinant test. Both use cosine-weighted directions, the same per-row rotation, a single diffuse bounce and a visibility ray from the bounce to each point light. A miss contributes zero. The position offset is 0.0001 in normalized scene units. Even-numbered lights are warm and odd-numbered lights are cool. Neither path adds direct lighting or a sky term.

Keeping the original global query ID preserves the sequence for each row when tracing only the validation set. CPU geometry, visibility and accumulation use double precision. Query positions, normals, the initial angular phase and returned samples use Float32. Silhouette hits and nearly coincident surfaces can diverge across implementations. Agreement tests the two implementations of this estimator. It cannot establish convergence to a many-bounce lighting solution.

With `--compare-metal`, the `metal` and `neural` entries compare the mixed Metal samples and neural predictions against the CPU samples. `perLayerMetal` checks each lamp separately at unit gain. `neuralAgainstMetal` gives the original neural validation metric for comparison. Relative MSE divides total squared RGB residual by total squared reference energy. When that energy is at most 10⁻¹², relative MSE is omitted. Peak and RMS RGB distances remain available.

## Door experiment

`door-study` accepts the procedural room only. It uses the project's lamp count, gains, ray budget and grid exponent, removes the two blocks and adds a partition at x = 1 m. An opaque, two-sided leaf 0.8 m wide and 1.64 m high pivots around a vertical hinge at z = 0.6 m. It swings toward +X. The angles are 0°, 22.5°, 45°, 67.5° and 90°. All five runs use the same 280 held-out receivers on the five original room surfaces.

The study independently traces each angle. It compares the resulting mixed irradiance with both a fixed closed-door estimate and a linear blend of the two traced endpoints, using angle divided by 90° as the blend weight. `meanWarmRGBLeft` measures lamp 0 on the left of the partition. This lamp is physically on the right, so a fully closed partition should block its contribution.

A changed receiver has RGB distance above 2% of the closed RGB magnitude with a 0.001 magnitude floor. The candidate bounds are a half-open box in finest-grid cells, with surface samples on the upper face clamped to the last cell. When nothing crosses the threshold, `changedEndpoints` is absent. This box describes changed **sampled receivers**. It cannot certify that every point outside it is unchanged.

The experiment emits no patch assets. It measures neither trained endpoint reconstruction nor latent blending. Arbitrary glTF state groups, a frozen-decoder fitter, compact patch storage and overlap handling remain future work.

## Observed results

On an Apple M5, five release CPU-only runs over the two-layer [sample](../Examples/Sample.nlightproject) took a median 6.46 ms for 840 held-out receivers at 32 rays each, with 832 lit receivers. The timer includes input packing, CPU tree construction and tracing. It excludes project loading, patch subdivision, training, reporting and rendering. The native Xcode debug CLI and SwiftPM release CLI produced identical Float32 CPU rows across all 5,880 receivers on this fixture. Original Metal sample and trained field bytes were unchanged.

| Held-out comparison | Relative MSE | Peak RGB distance |
| --- | ---: | ---: |
| Metal sampler against CPU | 2.19 × 10⁻¹⁴ | 0.000000393 |
| Neural field against CPU | 0.00603790 | 0.158562 |
| Neural field against Metal | 0.00603790 | 0.158562 |

The door experiment used the same two lamp gains and ray count. Here are the mixed-irradiance errors relative to tracing each pose separately.

| Door angle | Closed-only relative MSE | Endpoint blend relative MSE | Mean red from lamp 0 on left |
| ---: | ---: | ---: | ---: |
| 0° | 0 | 0 | 0 |
| 22.5° | 0.003173 | 0.005506 | 0.008504 |
| 45° | 0.009540 | 0.013097 | 0.022565 |
| 67.5° | 0.041454 | 0.008892 | 0.057080 |
| 90° | 0.059261 | 0 | 0.061193 |

The endpoint blend has zero error at its endpoints by construction. It was worse than holding the closed state at 22.5° and 45°. Of 280 receivers, 269 crossed the change threshold. Their enclosing box covered the entire 8 × 8 × 8 grid, offering no spatial saving in this small room.

Run `swift test -j 3` to exercise [the CPU checks](../Tests/KitTests/CPUReferenceTests.swift). They cover dark misses, rejected query IDs, global sampling order, nonuniform gains, per-lamp comparisons at 1, 2, 8, 16 and 32 layers, the editor's displayed held-out metric, all five angles, a near-black tolerance and a no-change case. These fixture-specific checks do not guarantee accuracy or performance on imported levels.
