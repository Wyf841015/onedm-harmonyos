import os
from pyrogram import Client, filters
app=Client("bot",api_id=int(os.environ["API_ID"]),api_hash=os.environ["API_HASH"],bot_token=os.environ["BOT_TOKEN"])
@app.on_message(filters.document|filters.video|filters.audio|filters.photo)
async def h(c,m):
    path=await m.download()
    await m.reply_text(f"已收到 {os.path.basename(path)}")
app.run()
