# Brief Case Management on Google Cloud Marketplace

Case management for courts and tribunals, installed in your own Google Cloud project on Google Kubernetes Engine.

This repository holds the installation files of the Google Cloud Marketplace listing. The application itself comes as container images
with the listing.

**Start with the [user guide](docs/user-guide.md).** It says what you need, how to install, and how to set up the first court.

To see it first, take the [product tour](docs/product-tour.md).

| Path | What it is |
| --- | --- |
| [docs/user-guide.md](docs/user-guide.md) | The installation guide |
| [docs/product-tour.md](docs/product-tour.md) | What Brief looks like, in pictures |
| [setup.sh](setup.sh) | Prepares your Google Cloud project: cluster, database, bucket, keys and secrets |
| [schema.yaml](schema.yaml) | The installation form of the listing |
| [chart/](chart) | The Helm chart that the listing installs |
| [data-test/](data-test) | What Google's automatic check installs |
| [Dockerfile](Dockerfile) | Builds the installer of the listing |

Releases before 9.1.1 held another version of the product. Their files are in
[their own repository](https://github.com/BriefCMS/ElexRatio-On-GCP).

## Support

[support@elexratio.com](mailto:support@elexratio.com)

## Licence

The files in this repository are under the [Apache License 2.0](LICENSE). The licence does not cover the application's container images.
