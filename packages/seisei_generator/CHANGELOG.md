## Unreleased

- Schemas that contain themselves through another class or a union are build
  errors, as the README says, instead of code that does not compile.
- Whole numbers written as doubles (`3.0`) decode into `int` fields.
- A default that names a private static member of the class compiles, and a
  field set by `this._title` keeps its `@SchemaField` and doc comment.
- Generated parts carry `// ignore_for_file: type=lint`.
- **Breaking:** generated code targets kiso schemas: `StringSchema`,
  `IntegerSchema`, `NumberSchema`, `BooleanSchema`, `ListSchema`,
  `TaggedSchema` for sealed classes, and `.nullable()` for nullable fields,
  in `required` and `optional` maps. `_$XSchema` and `_$XVariants` are
  `final` rather than `const`, so expose them as `static final`. An unknown
  discriminator throws `SeiseiException` with `decodeFailed`.
- **Breaking:** the Dart SDK lower bound is now `3.14.0`, the floor of the
  shared `kiso` package.

## 0.3.0-dev.0

`0.2.0-dev.0` was never published, so this is the first release with the
changes listed under it too.

- Move to the shared Seisei package version. Pass the generated schema to
  `GenerationRequest.structured(schema: ..., fromJson: ...)`.

## 0.2.0-dev.0

- Add the `build_runner` generator for `@GenerateSchema` classes. It emits a
  const `ObjectSchema` and a typed decoder per class, and a discriminated
  union plus dispatching decoder per `sealed` class.
