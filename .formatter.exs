spark_locals_without_parens = [
  acl: 1,
  action: 1,
  action: 2,
  as: 1,
  command: 1,
  command: 2,
  base: 1,
  desired_attributes: 1,
  direction: 1,
  payload_format: 1,
  qos: 1,
  reply: 1,
  reply_format: 1,
  reported_attributes: 1,
  retain: 1,
  timeout: 1,
  topic: 1,
  topic: 2
]

[
  import_deps: [:ash, :spark],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: spark_locals_without_parens,
  export: [
    locals_without_parens: spark_locals_without_parens
  ]
]
