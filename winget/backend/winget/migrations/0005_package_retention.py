from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ("winget", "0004_alter_wingetinstalled_id_alter_wingetjob_id_and_more"),
    ]

    operations = [
        migrations.AddField(
            model_name="wingetsettings",
            name="package_retention_days",
            field=models.IntegerField(default=14),
        ),
    ]
