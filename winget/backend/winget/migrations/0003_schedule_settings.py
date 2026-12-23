from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ("winget", "0002_notify_settings"),
    ]

    operations = [
        migrations.AddField(
            model_name="wingetsettings",
            name="auto_upgrade_recurrence",
            field=models.CharField(default="daily", max_length=7),
        ),
        migrations.AddField(
            model_name="wingetsettings",
            name="auto_upgrade_day_of_week",
            field=models.IntegerField(blank=True, null=True),
        ),
        migrations.AddField(
            model_name="wingetsettings",
            name="auto_upgrade_day_of_month",
            field=models.IntegerField(blank=True, null=True),
        ),
    ]
