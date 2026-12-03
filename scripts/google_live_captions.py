"""Google STT v2 Cantonese stream. Input is 16 kHz mono signed PCM."""
from bisect import bisect_left
import datetime
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

from google import auth
from google.api_core import exceptions
from google.api_core.client_options import ClientOptions
from google.auth.exceptions import DefaultCredentialsError, RefreshError
from google.cloud import speech_v2
from google.cloud.speech_v2.types import cloud_speech as stt
from google.oauth2.credentials import Credentials

REGION = "asia-southeast1"
CHUNK_BYTES = 3200  # 100 ms of 16 kHz mono PCM.
STREAM_CHUNKS = 4 * 60 * 32000 // CHUNK_BYTES  # Rotate before the service's five-minute limit.


def credentials(project):
    try:
        return auth.default(scopes=["https://www.googleapis.com/auth/cloud-platform"],
                            quota_project_id=project)[0]
    except DefaultCredentialsError:
        # Finder apps need not inherit the shell PATH. Keep tokens in process memory.
        cli = shutil.which("gcloud") or str(Path.home() / ".local/bin/gcloud")
        if not os.access(cli, os.X_OK):
            raise

        def refresh(request, scopes=None):
            token = subprocess.run([cli, "auth", "print-access-token", "--quiet"], check=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   stdin=subprocess.DEVNULL, timeout=20, text=True).stdout.strip()
            if not token:
                raise RefreshError("No active Google Cloud login")
            return token, datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) + datetime.timedelta(minutes=10)

        return Credentials(token=None, refresh_handler=refresh, quota_project_id=project)


class StreamTurns:
    """Map each response to the first voiced block after the previous final boundary."""

    def __init__(self, first_frame, publish):
        self.position = self.boundary = self.first_frame = first_frame
        self.voiced = []  # One position per 100 ms at most, reset at stream rotation.
        self.start = None
        self.publish = publish

    def observe(self, block):
        from qwen_live_captions import voice_offset
        onset = voice_offset(block)
        if onset is not None:
            self.voiced.append(self.position + onset)
        self.position += len(block) // 2

    def update(self, result, text, final):
        end = self.first_frame + round(result.result_end_offset.total_seconds() * 16000)
        if self.start is None:
            index = bisect_left(self.voiced, self.boundary)
            candidate = self.voiced[index] if index < len(self.voiced) else self.boundary
            self.start = candidate if candidate <= end else self.boundary
        if final:
            self.publish(start=self.start, commit=text)
            self.boundary = max(end, self.start + 1)
            self.start = None
        else:
            self.publish(start=self.start, partial=text)


def recognize(client, source, project, emit, chunks_per_stream=STREAM_CHUNKS, on_turn=None):
    config = stt.StreamingRecognitionConfig(
        config=stt.RecognitionConfig(
            explicit_decoding_config=stt.ExplicitDecodingConfig(
                encoding=stt.ExplicitDecodingConfig.AudioEncoding.LINEAR16,
                sample_rate_hertz=16000, audio_channel_count=1),
            model="chirp_2", language_codes=["yue-Hant-HK"]),
        streaming_features=stt.StreamingRecognitionFeatures(interim_results=True))
    recognizer = f"projects/{project}/locations/{REGION}/recognizers/_"
    position = 0
    while first := source.read(CHUNK_BYTES):
        turns = StreamTurns(position, on_turn) if on_turn else None
        sent_all = False

        def requests():
            nonlocal sent_all
            yield stt.StreamingRecognizeRequest(recognizer=recognizer, streaming_config=config)
            block = first
            for index in range(chunks_per_stream):
                if index:
                    block = source.read(CHUNK_BYTES)
                    if not block:
                        break
                if turns:
                    turns.observe(block)
                yield stt.StreamingRecognizeRequest(audio=block)
            sent_all = True

        for response in client.streaming_recognize(requests=requests(), timeout=290):
            results = [r for r in response.results if r.alternatives]
            committed, interim = [], []
            for result in results:
                text = result.alternatives[0].transcript
                (committed if result.is_final else interim).append(text)
                if turns and result.is_final:
                    turns.update(result, text, True)
            if turns and interim:
                turns.update(results[-1], "".join(interim), False)
            if emit and response.results:
                emit(committed="\n".join(committed), partial="".join(interim))
        if turns:
            if not sent_all or turns.start is not None:
                raise RuntimeError("Google ended the recognition stream before finalizing audio.")
            position = turns.position
    if emit:
        emit(finished=True)


def emit(**event):
    print(json.dumps(event, ensure_ascii=False), flush=True)


def make_client(project):
    options = ClientOptions(api_endpoint=f"{REGION}-speech.googleapis.com")
    return speech_v2.SpeechClient(credentials=credentials(project), client_options=options)


def google_error(error):
    if isinstance(error, (DefaultCredentialsError, RefreshError, subprocess.SubprocessError, exceptions.Unauthenticated)):
        return "Google sign-in required. Run gcloud auth application-default login."
    if isinstance(error, exceptions.PermissionDenied):
        return "Google denied access. Check Speech-to-Text API, billing and project permissions."
    if isinstance(error, exceptions.GoogleAPICallError):
        return f"Google Speech request failed ({type(error).__name__})."
    if isinstance(error, RuntimeError):
        return str(error)
    return "Google Speech could not connect. Check the SDK and Google Cloud login."


def main(project):
    try:
        with make_client(project) as client:
            recognize(client, sys.stdin.buffer, project, emit)
    except Exception as error:
        emit(error=google_error(error))


if __name__ == "__main__":
    main(sys.argv[1])
