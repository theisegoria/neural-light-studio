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

The [C++ reference](../Sources/Baker/Reference.cpp) builds a separate median tree over triangle centroids and tests supporting planes with precomputed dual-basis coordinates. The [Metal sampler](../Sources/Kit/Sampling.swift) uses escape indices and a ray/triangle determinant test. Both use cosine-weighted directions, the same per-row rotation, a single diffuse bounce and a visibility ray from the bounce to each light. [Explicit rigs](Lights.md) add spot cones and directional lights to both paths. A miss contributes zero. The position offset is 0.0001 in normalized scene units. Even-numbered lights are warm and odd-numbered lights are cool. Neither path adds direct lighting or a sky term.

Keeping the original global query ID preserves the sequence for each row when tracing only the validation set. CPU geometry, visibility and accumulation use double precision. Query positions, normals, the initial angular phase and returned samples use Float32. Silhouette hits and nearly coincident surfaces can diverge across implementations. Agreement tests the two implementations of this estimator. It cannot establish convergence to a many-bounce lighting solution.

With `--compare-metal`, the `metal` and `neural` entries compare the mixed Metal samples and neural predictions against the CPU samples. `perLayerMetal` checks each lamp separately at unit gain. `neuralAgainstMetal` gives the original neural validation metric for comparison. Relative MSE divides total squared RGB residual by total squared reference energy. When that energy is at most 10⁻¹², relative MSE is omitted. Peak and RMS RGB distances remain available.

## Door experiment

`door-study` accepts the procedural room only. It uses the project's lamp count, gains, ray budget and grid exponent, removes the two blocks and adds a partition at x = 1 m. An opaque, two-sided leaf 0.8 m wide and 1.64 m high pivots around a vertical hinge at z = 0.6 m. It swings toward +X. The angles are 0°, 22.5°, 45°, 67.5° and 90°. All five runs use the same 280 held-out receivers on the five original room surfaces.

The study independently traces each angle. It compares the resulting mixed irradiance with both a fixed closed-door estimate and a linear blend of the two traced endpoints, using angle divided by 90° as the blend weight. `meanWarmRGBLeft` measures lamp 0 on the left of the partition. This lamp is physically on the right, so a fully closed partition should block its contribution.

A changed receiver has RGB distance above 2% of the closed RGB magnitude with a 0.001 magnitude floor. The candidate bounds are a half-open box in finest-grid cells, with surface samples on the upper face clamped to the last cell. When nothing crosses the threshold, `changedEndpoints` is absent. This box describes changed **sampled receivers**. It cannot certify that every point outside it is unchanged.

The reference-only `door-study` command emits no patch assets. Use [the separate bake](#export-a-hinged-door) to measure trained endpoints and runtime blending.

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

## Export a hinged door

Choose **Door** (⌘6) with the sample open. Move **Door opening** through 0–90°. The slider drives an approximation of indirect light on the five fixed panels. The partition and moving leaf are unlit orientation guides. **Blend latents** switches to a single decode. **Export Door** saves both methods in a new folder. This workspace uses the CPU tracer, independently of the Compare workspace. The slider is a preview control and is not saved in the project.

From the checkout root, run the following with a fresh output directory.

```sh
swift build -c release -j 3
cli="$(swift build -c release --show-bin-path)/neural-light"
mkdir -p build
"$cli" door-bake Examples/Sample.nlightproject --out build/Door
"$cli" door-decode build/Door 0.5 0.2 0 1 0 1 0
"$cli" door-bake Examples/Sample.nlightproject --out build/Unchanged --degrees 0
```

The query takes the host weight, position in metres and unit normal. It uses the gains in `Door.json` and returns linear RGB. The C99 and Metal APIs also accept host gains. The optional `--degrees` argument sets the second endpoint in the range 0–90°, default 90°. At zero the two traces coincide. The report explains the absence of `Open.nlightpatch` and the query uses `Closed.nlight` alone.

Of 1,960 receivers, 280 are reserved before region selection and fitting. A finest-grid cell becomes active if any training receiver changes by more than 2% on any lamp, using the same 0.001 floor as the reference study. Each cell is a separate axis-aligned box. The mask avoids changing interior cells simply because the enclosing bounds span the room. It also means unseen cells keep the closed lighting, and there can be discontinuities at mask edges.

The closed model and independent open comparison each train for the configured epoch count. The patch starts from the quantized closed grids and runs twice as many grid-only epochs using open rows inside the mask. Its decoder stays frozen. The [sidecar](NLIGHT_FORMAT.md#nlp1-hinged-door-sidecar) contains changed vertices and two bitsets. The host expands it into one extra field at load. The storage saving applies to distribution, while this implementation still holds two fields and the sidecar in memory. One procedural group is supported. Imported glTF nodes, multiple groups, overlap order and continuously traced runtime lighting remain outside this preview.

### Sample measurements

One release run on the two-layer sample used 32 rays and six epochs per full field. Of 512 cells, 260 were active, including all 280 held-out receivers. The patch added 3,823 bytes versus 17,248 for a second field, a 77.8% reduction in incremental field storage. The report and decoder sources are excluded from both counts. Training took 19.58 ms for closed, 37.63 ms for the 12-epoch patch and 19.54 ms for the independent open field. The patch trades more offline fitting time for fewer shipped bytes.

| Angle | Closed field | Traced endpoint blend | Decoded output blend | Requantized latent blend |
| ---: | ---: | ---: | ---: | ---: |
| 0° | 0.010318 | 0 | 0.010318 | 0.010318 |
| 22.5° | 0.012053 | 0.005506 | 0.013115 | 0.013859 |
| 45° | 0.017954 | 0.013097 | 0.019234 | 0.021017 |
| 67.5° | 0.050088 | 0.008892 | 0.019365 | 0.020433 |
| 90° | 0.066364 | 0 | 0.012513 | 0.012513 |

Each entry is relative MSE against a separate CPU trace at that angle. The independently trained open field scored 0.011618. The patch scored 1.077× that value on this fixture. Holding the closed model was more accurate at 22.5° and 45° than either approximation. At 45°, output blending took 0.356 ms for the 280 queries. Latent blending took 0.182 ms plus 0.022 ms to rebuild the temporary field. These single-run Swift and C timings include result collection and exclude rendering. They are diagnostics, not frame-rate guarantees.

[Door tests](../Tests/KitTests/DoorPatchTests.swift) check the sample endpoint ratio, frozen weights, unchanged cells, corrupt data rejection, no-change fitting and C99/Metal agreement. On this Mac the two blending methods across three weights and 283 positions produced a peak RGB distance of 3.43 × 10⁻⁷ or less.
