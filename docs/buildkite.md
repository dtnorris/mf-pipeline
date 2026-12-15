# Buildkite

Use the public HTTPS checkout for `dtnorris/mf-pipeline`, the default
cluster and `main` as the default branch. Paste this single upload step
into the pipeline configuration. The repository supplies the test step.

```yaml
steps:
  - label: "MF — load repository pipeline"
    key: mf-bootstrap
    agents:
      queue: act-macos
    timeout_in_minutes: 5
    command: buildkite-agent pipeline upload .buildkite/pipeline.yml
```

Enable branch and pull request builds and publish one GitHub commit
status per build. Skip duplicate PR builds for the same branch and
commit. Keep third-party fork builds disabled on the self-hosted queue.
Only trusted contributors should have push access.

For the first rollout, create the pipeline without starting a build on
`main`. Build the branch that contains the new files. After the first
successful run, require the observed pipeline status on `main` in GitHub.

## Public test job

Both steps use `act-macos`. The test job needs Git, Ruby 4.0, Bundler
and HTTPS access to GitHub and RubyGems. It installs the locked gems if
needed and checks out the public reader at the revision in
`.buildkite/test.sh`. Keep the reader revision in sync with the README.
Commit intentional dependency updates with `Gemfile.lock`.

Run `bash .buildkite/test.sh` from the repository root to reproduce
the job. It runs `bundle exec rake test:contract` once, including both
suites, coverage, runtime checks, Minitest lint and file independence.
The existing budgets apply. Dependency installation and reader checkout
are outside the timed tests.

All fixtures are synthetic. The job needs no personal configuration,
data checkout, catalog, source PDF or private repository credentials.
The reader is temporary. No coverage files or other artifacts are
uploaded.
