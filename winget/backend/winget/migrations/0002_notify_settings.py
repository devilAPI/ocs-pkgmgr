from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ("winget", "0001_initial"),
    ]

    operations = [
        migrations.AddField(
            model_name="wingetsettings",
            name="auto_upgrade_notify_enabled",
            field=models.BooleanField(default=False),
        ),
        migrations.AddField(
            model_name="wingetsettings",
            name="auto_upgrade_notify_email",
            field=models.EmailField(blank=True, default=""),
        ),
    ]
