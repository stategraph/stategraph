## Production

We deploy to production using the `production` DEPLOYMENT_KIND of `docker/stategraph/Dockerfile`

## Testing

1. We test using the `development` DEPLOYMENT_KIND of `docker/stategraph/Dockerfile`. This is used
   for the `.github/workflow/test.yml` testing workflow, for Linux runners.
2. We also test on MacOS using `.github/workflow/test-macos.yml`.

As a consequence, if `docker/stategraph/Dockerfile` is modified in a way that impacts the `development` DEPLOYMENT_KIND,
one must check if `.github/workflow/test-macos.yml` must be adapted accordingly.
